#!/usr/bin/env python3
"""Create the MLflow artifact bucket on the S3 store if it does not exist yet (idempotent).

Installed in the image as `mlflow-create-bucket`, used by the one-shot `create-bucket` service in
docker-compose.yml. Reads:
  MLFLOW_S3_ENDPOINT_URL, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_DEFAULT_REGION, S3_BUCKET
"""

import os
import sys
import time

import boto3
from botocore.config import Config
from botocore.exceptions import ClientError, EndpointConnectionError

endpoint = os.environ["MLFLOW_S3_ENDPOINT_URL"]
bucket = os.environ["S3_BUCKET"]
s3 = boto3.client(
    "s3",
    endpoint_url=endpoint,
    region_name=os.environ.get("AWS_DEFAULT_REGION", "us-east-1"),
    config=Config(s3={"addressing_style": "path"}, retries={"max_attempts": 3}),
)

for attempt in range(30):
    try:
        s3.head_bucket(Bucket=bucket)
        print(f"create-bucket: bucket '{bucket}' already exists")
        sys.exit(0)
    except ClientError as e:
        if e.response.get("Error", {}).get("Code") in ("404", "NoSuchBucket", "NotFound"):
            s3.create_bucket(Bucket=bucket)
            print(f"create-bucket: bucket '{bucket}' created")
            sys.exit(0)
        print(f"create-bucket: {e.response.get('Error', {}).get('Code')}: check the S3 keys", file=sys.stderr)
        sys.exit(1)
    except EndpointConnectionError:
        time.sleep(2)

print(f"create-bucket: S3 store at {endpoint} not reachable", file=sys.stderr)
sys.exit(1)
