"""
Firehose transform for CloudWatch Logs -> OpenSearch.

Native Firehose "Decompress source records" is NOT supported for the OpenSearch
destination (only S3/Splunk/Snowflake), so we do it in a Lambda transform, which
IS supported for OpenSearch.

CloudWatch Logs delivers each Firehose record as a gzip-compressed JSON envelope:
  {"messageType":"DATA_MESSAGE","owner":..,"logGroup":..,"logStream":..,
   "logEvents":[{"id":..,"timestamp":..,"message":".."}, ...]}

This function decompresses each record and emits the decompressed envelope as a
single JSON document (1 input record -> 1 output document). OpenSearch indexes it
as a valid JSON doc with a nested logEvents[] array (searchable via full text,
e.g. query_string "503"). CONTROL_MESSAGE keep-alives are dropped.
"""
import base64
import gzip
import json


def handler(event, context):
    output = []
    for record in event["records"]:
        record_id = record["recordId"]
        try:
            raw = base64.b64decode(record["data"])
            envelope = json.loads(gzip.decompress(raw))
        except Exception:
            # Not gzip/JSON as expected — let Firehose route it to S3 backup.
            output.append({"recordId": record_id, "result": "ProcessingFailed", "data": record["data"]})
            continue

        # Subscription keep-alives carry no log data.
        if envelope.get("messageType") != "DATA_MESSAGE":
            output.append({"recordId": record_id, "result": "Dropped"})
            continue

        doc = (json.dumps(envelope) + "\n").encode("utf-8")
        output.append({
            "recordId": record_id,
            "result": "Ok",
            "data": base64.b64encode(doc).decode("utf-8"),
        })

    return {"records": output}
