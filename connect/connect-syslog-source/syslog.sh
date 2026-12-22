#!/bin/bash
set -e

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null && pwd )"
source ${DIR}/../../scripts/utils.sh

if [ ! -z "$TAG_BASE" ] && version_gt $TAG_BASE "7.9.99" && [ ! -z "$CONNECTOR_TAG" ] && ! version_gt $CONNECTOR_TAG "1.5.11"
then
     logwarn "minimal supported connector version is 1.5.12 for CP 8.0"
     logwarn "see https://docs.confluent.io/platform/current/connect/supported-connector-version-8.0.html#supported-connector-versions-in-cp-8-0"
     exit 111
fi

PLAYGROUND_ENVIRONMENT=${PLAYGROUND_ENVIRONMENT:-"plaintext"}
playground start-environment --environment "${PLAYGROUND_ENVIRONMENT}" --docker-compose-override-file "${PWD}/docker-compose.plaintext.yml"

# Record the architecture the connect worker actually runs on (s390x certification evidence:
# under QEMU uname -m would report x86_64)
log "connect container arch: $(docker exec connect uname -m 2>/dev/null || echo unknown)"
docker exec connect java -XshowSettings:properties -version 2>&1 | grep -E "os.arch|java.vm.name" || true

# netty.event.group.type defaults to EPOLL only when netty's native epoll library loads, and
# syslog.ssl.provider defaults to OPENSSL only when netty-tcnative loads; otherwise NIO / JDK.
log "Resolved native-dependent defaults (netty.event.group.type, syslog.ssl.provider)"
RESOLVED_DEFAULTS=""
for i in $(seq 1 12)
do
     RESOLVED_DEFAULTS=$(curl -s -X PUT -H "Content-Type: application/json" \
          --data '{"connector.class": "io.confluent.connect.syslog.SyslogSourceConnector", "syslog.listener": "TCPSSL", "syslog.port": "5455"}' \
          http://localhost:8083/connector-plugins/SyslogSourceConnector/config/validate \
          | jq -r '.configs[].definition | select(.name == "netty.event.group.type" or .name == "syslog.ssl.provider") | "\(.name) = \(.default_value)"' 2>/dev/null)
     [ $(echo "$RESOLVED_DEFAULTS" | grep -c " = ") -eq 2 ] && break
     sleep 5
done
if [ $(echo "$RESOLVED_DEFAULTS" | grep -c " = ") -ne 2 ]
then
     logerror "could not resolve netty.event.group.type / syslog.ssl.provider defaults"
     exit 1
fi
echo "$RESOLVED_DEFAULTS"

# s390x: itsthenetwork/alpine-ncat publishes no s390x image, so ncat runs emulated under QEMU,
# whose AES-NI emulation corrupts TLS. OPENSSL_ia32cap=0x0 disables the emulated AES-NI path.
# Empty (no-op) off s390x.
OPENSSL_IA32CAP_ENV=""
if [ "$(uname -m)" = "s390x" ]; then
  OPENSSL_IA32CAP_ENV="-e OPENSSL_ia32cap=0x0"
fi

log "Creating Syslog Source connector"
playground connector create-or-update --connector syslog-source  << EOF
{
     "tasks.max": "1",
     "connector.class": "io.confluent.connect.syslog.SyslogSourceConnector",
     "syslog.port": "5454",
     "syslog.listener": "TCP",
     "confluent.license": "",
     "confluent.topic.bootstrap.servers": "broker:9092",
     "confluent.topic.replication.factor": "1"
}
EOF


sleep 10

log "Test with sample syslog-formatted message sent via netcat"
echo "<34>1 2003-10-11T22:14:15.003Z mymachine.example.com su - ID47 - Your refrigerator is running" | docker run -i --rm --network=host subfuzion/netcat -v -w 0 localhost 5454

sleep 5

log "Verify we have received the data in syslog topic"
playground topic consume --topic syslog --min-expected-messages 1 --timeout 60

log "Copying certs to container"
docker cp ${DIR}/example.key.pem connect:/
docker cp ${DIR}/example.crt.pem connect:/

log "Creating Syslog Source connector with TCPSSL listener (default syslog.ssl.provider)"
playground connector create-or-update --connector syslog-source-ssl  << EOF
{
     "tasks.max": "1",
     "connector.class": "io.confluent.connect.syslog.SyslogSourceConnector",
     "syslog.port": "5455",
     "syslog.listener": "TCPSSL",
     "topic": "syslog-ssl",
     "confluent.license": "",
     "confluent.topic.bootstrap.servers": "broker:9092",
     "confluent.topic.replication.factor": "1",
     "syslog.ssl.key.path": "/example.key.pem",
     "syslog.ssl.cert.chain.path": "/example.crt.pem"
}
EOF

sleep 10

log "Test with sample syslog-formatted message sent via ncat over TLS"
echo "<34>1 2003-10-11T22:14:15.003Z mymachine.example.com su - ID47 - Your refrigerator is running over TLS" | docker run -i --rm --network=host ${OPENSSL_IA32CAP_ENV} itsthenetwork/alpine-ncat --ssl --send-only -v localhost 5455

sleep 5

log "Verify we have received the data in syslog-ssl topic"
playground topic consume --topic syslog-ssl --min-expected-messages 1 --timeout 60

log "Creating Syslog Source connector with UDP listener"
playground connector create-or-update --connector syslog-source-udp  << EOF
{
     "tasks.max": "1",
     "connector.class": "io.confluent.connect.syslog.SyslogSourceConnector",
     "syslog.port": "5456",
     "syslog.listener": "UDP",
     "topic": "syslog-udp",
     "confluent.license": "",
     "confluent.topic.bootstrap.servers": "broker:9092",
     "confluent.topic.replication.factor": "1"
}
EOF

sleep 10

# Sent from inside the connect container with bash's /dev/udp; UDP is connectionless, so the
# message is sent 3 times and at least 1 is expected.
log "Test with sample syslog-formatted message sent over UDP"
for i in 1 2 3
do
     docker exec connect bash -c 'echo "<34>1 2003-10-11T22:14:15.003Z mymachine.example.com su - ID47 - Your refrigerator is running over UDP" > /dev/udp/127.0.0.1/5456'
     sleep 1
done

sleep 5

log "Verify we have received the data in syslog-udp topic"
playground topic consume --topic syslog-udp --min-expected-messages 1 --timeout 60

log "Check the connect log for native library load failures"
if docker logs connect 2>&1 | grep -E "UnsatisfiedLinkError"
then
     logerror "native library load failure found in connect log"
     exit 1
fi
log "no UnsatisfiedLinkError in connect log"