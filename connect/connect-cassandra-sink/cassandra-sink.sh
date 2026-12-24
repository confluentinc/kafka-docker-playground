#!/bin/bash
set -e

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null && pwd )"
source ${DIR}/../../scripts/utils.sh

if [ ! -z "$TAG_BASE" ] && version_gt $TAG_BASE "7.9.99" && [ ! -z "$CONNECTOR_TAG" ] && ! version_gt $CONNECTOR_TAG "2.0.10"
then
     logwarn "minimal supported connector version is 2.0.11 for CP 8.0"
     logwarn "see https://docs.confluent.io/platform/current/connect/supported-connector-version-8.0.html#supported-connector-versions-in-cp-8-0"
     exit 111
fi

if is_s390x
then
     # cassandra:3.0 has no s390x image, so it runs amd64 under QEMU, where its JIT-compiled JVM never
     # finished starting. Interpreted mode (-Xint) is the QEMU workaround for JVM containers, but it is
     # much slower, so also allow a longer startup wait. Not applied on native hosts.
     export CASSANDRA_JAVA_TOOL_OPTIONS="-Xint"
     CASSANDRA_MAX_WAIT_SECS=${CASSANDRA_MAX_WAIT_SECS:-1200}
     # The connector's startup statement (keyspace/table creation) exceeded the driver's 2s default
     # (DriverTimeoutException: Query timed out after PT2S) against the emulated Cassandra.
     CASSANDRA_EXECUTE_TIMEOUT_CONFIG='"cassandra.execute.timeout.ms": "120000",'
fi

PLAYGROUND_ENVIRONMENT=${PLAYGROUND_ENVIRONMENT:-"plaintext"}
playground start-environment --environment "${PLAYGROUND_ENVIRONMENT}" --docker-compose-override-file "${PWD}/docker-compose.plaintext.yml"


log "Getting value for cassandra.local.datacenter (2.0.x only), see https://docs.confluent.io/kafka-connect-cassandra/current/index.html#upgrading-to-version-2-0-x"
# The cassandra container is "started" long before it accepts CQL connections (port 9042),
# which takes several minutes when emulated (e.g. amd64 image under QEMU on s390x).
# Retry until cqlsh returns a datacenter instead of failing on "Connection refused".
CASSANDRA_MAX_WAIT_SECS=${CASSANDRA_MAX_WAIT_SECS:-600}
CASSANDRA_WAITED_SECS=0
DATACENTER=""
until DATACENTER=$(docker exec cassandra cqlsh -e 'SELECT data_center FROM system.local;' 2>/dev/null | head -4 | tail -1 | tr -d ' ') && [ -n "$DATACENTER" ]
do
     if [ $CASSANDRA_WAITED_SECS -ge $CASSANDRA_MAX_WAIT_SECS ]
     then
          logerror "Cassandra did not accept CQL connections within ${CASSANDRA_MAX_WAIT_SECS}s"
          docker logs cassandra --tail 30 2>&1 || true
          exit 1
     fi
     log "Waiting for Cassandra to accept CQL connections (${CASSANDRA_WAITED_SECS}s elapsed)"
     sleep 10
     CASSANDRA_WAITED_SECS=$((CASSANDRA_WAITED_SECS + 10))
done
log "Cassandra datacenter is $DATACENTER"

log "Sending messages to topic topic1"
playground topic produce -t topic1 --nb-messages 10 --forced-value '{"f1": "value1"}' << 'EOF'
{
  "type": "record",
  "name": "myrecord",
  "fields": [
    {
      "name": "f1",
      "type": "string"
    }
  ]
}
EOF

log "Creating Cassandra Sink connector"
playground connector create-or-update --connector cassandra-sink  << EOF
{
     "connector.class": "io.confluent.connect.cassandra.CassandraSinkConnector",
     "tasks.max": "1",
     "topics" : "topic1",
     "cassandra.contact.points" : "cassandra",
     "cassandra.keyspace" : "test",
     "cassandra.consistency.level": "ONE",
     "cassandra.local.datacenter":"$DATACENTER",
     $CASSANDRA_EXECUTE_TIMEOUT_CONFIG
     "confluent.license": "",
     "confluent.topic.bootstrap.servers": "broker:9092",
     "confluent.topic.replication.factor": "1",
     "transforms": "createKey",
     "transforms.createKey.fields": "f1",
     "transforms.createKey.type": "org.apache.kafka.connect.transforms.ValueToKey"
}
EOF

sleep 15

log "Verify messages are in cassandra table test.topic1"
docker exec cassandra cqlsh -e 'select * from test.topic1;' > /tmp/result.log  2>&1
cat /tmp/result.log
grep "value1" /tmp/result.log