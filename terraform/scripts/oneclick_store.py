"""Private, immutable S3 checkpoints for the fixed team one-click lifecycle.

Only an injected AWS CLI adapter talks to AWS. It must capture output privately
and raise CloudError with the exact AWS error code. No artifact bytes are logged.
Mutations require an operation lock; locks never expire or transfer automatically.
"""
import base64
from contextlib import contextmanager
import hashlib
import json
import math
import os
from pathlib import Path
import re
import subprocess
import time
import uuid

ACCOUNT = '123456789012'
REGION = 'ap-northeast-2'
CLUSTER = 'worker-ants-dev'
BUCKET = 'worker-ants-dev-123456789012-tfstate'
PREFIX = 'oneclick/worker-ants-dev/v1/'
MAX_ARTIFACT_BYTES = 250 * 1024 * 1024
MAX_RECORD_BYTES = 2 * 1024 * 1024
MAX_CONTROL_BYTES = 64 * 1024


class CloudError(RuntimeError):
    def __init__(self, message, code=None):
        super().__init__(message)
        self.code = code


def require(condition, message):
    if not condition:
        raise ValueError(message)


def identifier(value):
    require(isinstance(value, str) and re.fullmatch(r'[0-9a-f]{32}', value), 'Invalid checkpoint identifier.')
    return value


def basename(value):
    require(isinstance(value, str) and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]{0,127}', value)
        and not value.endswith('.') and value.split('.')[0].upper() not in
        {'CON', 'PRN', 'AUX', 'NUL', *(f'COM{i}' for i in range(1, 10)), *(f'LPT{i}' for i in range(1, 10))},
        'Invalid artifact or phase name.')
    return value


def digest(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def encode(value):
    try:
        return json.dumps(value, sort_keys=True, separators=(',', ':'), allow_nan=False).encode('utf-8')
    except (TypeError, ValueError):
        raise ValueError('Checkpoint metadata is not valid JSON.') from None


class CheckpointStore:
    def __init__(self, aws, directory):
        self.aws = aws
        self.directory = Path(directory).absolute()
        self._workspace = None
        self._lease = None

    def _bucket(self, operation, *args):
        return self.aws('s3api', operation, '--bucket', BUCKET, '--expected-bucket-owner', ACCOUNT, *args)

    def _check_storage(self):
        require(self.aws('sts', 'get-caller-identity').get('Account') == ACCOUNT, 'Wrong AWS account.')
        require(self._bucket('get-bucket-location').get('LocationConstraint') == REGION, 'Wrong checkpoint bucket region.')
        block = self._bucket('get-public-access-block').get('PublicAccessBlockConfiguration', {})
        require(all(block.get(k) is True for k in ('BlockPublicAcls', 'IgnorePublicAcls', 'BlockPublicPolicy', 'RestrictPublicBuckets')),
            'Checkpoint bucket public access must be fully blocked.')
        ownership = self._bucket('get-bucket-ownership-controls').get('OwnershipControls', {}).get('Rules')
        require(ownership == [{'ObjectOwnership': 'BucketOwnerEnforced'}], 'Checkpoint bucket ownership must be enforced.')
        rules = self._bucket('get-bucket-encryption').get('ServerSideEncryptionConfiguration', {}).get('Rules', [])
        require(len(rules) == 1 and rules[0].get('ApplyServerSideEncryptionByDefault', {}).get('SSEAlgorithm') == 'AES256',
            'Checkpoint bucket must use AES256 encryption.')
        require(self._bucket('get-bucket-versioning').get('Status') == 'Enabled', 'Checkpoint bucket versioning must be enabled.')
        try:
            policy = self._bucket('get-bucket-policy-status')
            require(policy.get('PolicyStatus', {}).get('IsPublic') is False, 'Checkpoint bucket policy is public or unknown.')
        except CloudError as error:
            if error.code != 'NoSuchBucketPolicy':
                raise
        try:
            lifecycle = self._bucket('get-bucket-lifecycle-configuration')
        except CloudError as error:
            if error.code != 'NoSuchLifecycleConfiguration':
                raise
            lifecycle = {'Rules': []}
        require(isinstance(lifecycle.get('Rules'), list), 'Invalid checkpoint bucket lifecycle configuration.')
        for rule in lifecycle['Rules']:
            require(isinstance(rule, dict) and rule.get('Status') in ('Enabled', 'Disabled'), 'Unknown lifecycle rule.')
            if rule['Status'] == 'Disabled' or not any(k in rule for k in ('Expiration', 'NoncurrentVersionExpiration')):
                continue
            # Tags and size filters cannot prove the whole checkpoint namespace
            # safe. Conservatively reject any destructive rule with an overlapping
            # prefix, including rules for a descendant checkpoint/artifact.
            filt = rule.get('Filter', {})
            require(isinstance(filt, dict), 'Unknown lifecycle filter.')
            if 'And' in filt:
                require(isinstance(filt['And'], dict), 'Unknown lifecycle filter.')
                prefix = filt['And'].get('Prefix', '')
            else:
                prefix = filt.get('Prefix', rule.get('Prefix', ''))
            require(isinstance(prefix, str), 'Unknown lifecycle prefix.')
            require(not (PREFIX.startswith(prefix) or prefix.startswith(PREFIX)),
                'Lifecycle expiration can delete the durable checkpoint prefix.')

    def _path(self, suffix='data'):
        if self._workspace is None:
            require(not self.directory.is_symlink(), 'Checkpoint directory is unsafe.')
            self.directory.mkdir(parents=True, exist_ok=True)
            workspace = self.directory / ('checkpoint-store-' + uuid.uuid4().hex)
            # Python 3.12's Windows handling of mode 0700 creates a DACL that
            # prevents the existing PowerShell ACL helper from setting ownership.
            # No bytes are written until that helper has secured the directory.
            workspace.mkdir(mode=0o777 if os.name == 'nt' else 0o700)
            if os.name == 'nt':
                helper = Path(__file__).resolve().parents[2] / 'database/scripts/rds-backup/Protect-Directory.ps1'
                powershell = Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'
                result = subprocess.run([str(powershell), '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                    '-File', str(helper), '-Path', str(workspace)], capture_output=True,
                    creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0), timeout=60)
                require(result.returncode == 0, 'Could not protect the local checkpoint directory; no data was written.')
            self._workspace = workspace
        return self._workspace / (uuid.uuid4().hex + '-' + suffix)

    def _json_file(self, value, limit):
        body = encode(value)
        require(len(body) <= limit, 'Checkpoint metadata exceeds its size limit.')
        path = self._path('metadata.json')
        path.write_bytes(body)
        return path

    def _download(self, key, expected=None, limit=MAX_ARTIFACT_BYTES):
        path = self._path('download')
        try:
            # GET reports NoSuchKey precisely; HEAD's generic 404 cannot safely
            # distinguish a missing object from other missing-resource errors.
            result = self._bucket('get-object', '--key', key, '--checksum-mode', 'ENABLED', str(path))
            require(result.get('ServerSideEncryption') == 'AES256', 'Checkpoint object encryption mismatch.')
            size = result.get('ContentLength')
            require(type(size) is int and 0 <= size <= limit, 'Checkpoint object size is invalid.')
            checksum = result.get('ChecksumSHA256')
            require(isinstance(checksum, str) and re.fullmatch(r'[A-Za-z0-9+/]{43}=', checksum),
                'Checkpoint object lacks a full SHA256 checksum.')
            remote_digest = base64.b64decode(checksum, validate=True).hex()
            etag = result.get('ETag')
            require(isinstance(etag, str) and bool(etag) and etag != '*', 'Checkpoint object lacks an ETag.')
            descriptor = {'key': key, 'sha256': remote_digest, 'size': size}
            require(expected is None or descriptor == expected, 'Checkpoint object differs from its published evidence.')
            require(path.is_file() and not path.is_symlink() and path.stat().st_size == size and digest(path) == remote_digest,
                'Downloaded checkpoint SHA256 or size mismatch.')
            return path, descriptor, etag
        except BaseException:
            path.unlink(missing_ok=True)
            raise

    def _read_json(self, key, expected=None, limit=MAX_CONTROL_BYTES):
        path, descriptor, etag = self._download(key, expected, limit)
        def unique_pairs(pairs):
            result = {}
            for key, value in pairs:
                require(key not in result, 'Duplicate checkpoint metadata key.')
                result[key] = value
            return result
        try:
            value = json.loads(path.read_bytes(), object_pairs_hook=unique_pairs,
                parse_constant=lambda _: (_ for _ in ()).throw(ValueError('Invalid numeric checkpoint metadata.')))
            require(isinstance(value, dict), 'Checkpoint metadata must be an object.')
            return value, descriptor, etag
        except (UnicodeError, json.JSONDecodeError):
            raise ValueError('Checkpoint metadata is corrupt.') from None
        finally:
            path.unlink(missing_ok=True)

    def _optional_json(self, key, limit=MAX_CONTROL_BYTES):
        try:
            return self._read_json(key, limit=limit)
        except CloudError as error:
            if error.code != 'NoSuchKey':
                raise
            return None

    def _put(self, key, path, etag=None):
        require(path.is_file() and not path.is_symlink(), 'Checkpoint input is not a regular file.')
        size = path.stat().st_size
        require(size <= MAX_ARTIFACT_BYTES, 'Checkpoint artifact exceeds its size limit.')
        descriptor = {'key': key, 'sha256': digest(path), 'size': size}
        condition = ('--if-match', etag) if etag else ('--if-none-match', '*')
        result = self._bucket('put-object', '--key', key, '--body', str(path), *condition,
            '--server-side-encryption', 'AES256', '--checksum-algorithm', 'SHA256',
            '--checksum-sha256', base64.b64encode(bytes.fromhex(descriptor['sha256'])).decode('ascii'))
        return descriptor, result

    def _immutable(self, key, path, expected=None):
        expected = expected or {'key': key, 'sha256': digest(path), 'size': path.stat().st_size}
        try:
            self._put(key, path)
        except CloudError as error:
            # A retry may encounter its own successful earlier upload. It is
            # reusable only after checking the exact bytes, never by overwriting.
            if error.code != 'PreconditionFailed':
                raise
        downloaded, descriptor, _ = self._download(key, expected)
        downloaded.unlink()
        return descriptor

    def _assert_lease(self):
        require(self._lease is not None, 'Checkpoint mutation requires an operation lock.')
        value, _, etag = self._read_json(PREFIX + 'operation.lock')
        require(value == self._lease['record'] and etag == self._lease['etag'], 'Operation lock ownership changed.')
        return etag

    @contextmanager
    def lock(self, owner):
        require(isinstance(owner, str) and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._:-]{0,127}', owner), 'Invalid lock owner.')
        require(self._lease is None, 'Operation lock is already held by this store.')
        self._check_storage()
        record = {'version': 1, 'owner': owner, 'token': uuid.uuid4().hex, 'created_at': time.time()}
        path = self._json_file(record, MAX_CONTROL_BYTES)
        try:
            expected, _ = self._put(PREFIX + 'operation.lock', path)
        finally:
            path.unlink(missing_ok=True)
        # If verification fails, leave the lock in place for explicit inspection.
        value, _, etag = self._read_json(PREFIX + 'operation.lock', expected)
        require(value == record, 'Operation lock verification failed.')
        self._lease = {'record': record, 'etag': etag}
        try:
            yield self
        finally:
            try:
                etag = self._assert_lease()
                self._bucket('delete-object', '--key', PREFIX + 'operation.lock', '--if-match', etag)
            finally:
                self._lease = None

    @staticmethod
    def _source(record):
        require(isinstance(record, dict), 'Invalid checkpoint record.')
        source = record.get('source')
        require(isinstance(source, dict) and source.get('account') == ACCOUNT and source.get('region') == REGION
            and source.get('cluster') == CLUSTER, 'Checkpoint source belongs to another account, region or cluster.')

    @staticmethod
    def _descriptor(value, key):
        require(isinstance(value, dict) and set(value) == {'key', 'sha256', 'size'} and value['key'] == key
            and isinstance(value['sha256'], str) and re.fullmatch(r'[0-9a-f]{64}', value['sha256'])
            and type(value['size']) is int and 0 <= value['size'] <= MAX_ARTIFACT_BYTES,
            'Invalid checkpoint artifact evidence.')

    def _validate_record(self, checkpoint_id, record):
        self._source(record)
        require(record.get('version') == 1 and record.get('checkpoint_id') == checkpoint_id, 'Checkpoint identity mismatch.')
        previous = record.get('previous_checkpoint_id')
        if previous is not None:
            identifier(previous)
            require(previous != checkpoint_id, 'Checkpoint cannot replace itself.')
        artifacts = record.get('artifacts')
        require(isinstance(artifacts, dict) and bool(artifacts), 'Checkpoint has no artifact evidence.')
        for name, value in artifacts.items():
            basename(name)
            self._descriptor(value, PREFIX + 'checkpoints/' + checkpoint_id + '/artifacts/' + name)

    def _pointer(self, name='latest.json'):
        value = self._optional_json(PREFIX + name)
        if value is None:
            return None
        pointer, _, etag = value
        require(pointer.get('version') == 1, 'Invalid checkpoint pointer.')
        checkpoint_id = identifier(pointer.get('checkpoint_id'))
        self._descriptor(pointer.get('record'), PREFIX + 'checkpoints/' + checkpoint_id + '/record.json')
        return pointer, etag

    def _load(self, checkpoint_id, expected=None):
        record, descriptor, _ = self._read_json(PREFIX + 'checkpoints/' + checkpoint_id + '/record.json',
            expected, MAX_RECORD_BYTES)
        self._validate_record(checkpoint_id, record)
        return record, descriptor

    def latest(self):
        self._check_storage()
        current = self._pointer()
        if current is None:
            return None
        pointer, _ = current
        # Missing/corrupt targets propagate. Never search for an older checkpoint.
        return self._load(pointer['checkpoint_id'], pointer['record'])[0]

    def intent(self):
        """Return the exact unfinished shutdown intent, never a completed fallback."""
        self._check_storage()
        current = self._pointer('intent.json')
        if current is None:
            return None
        pointer, _ = current
        return self._load(pointer['checkpoint_id'], pointer['record'])[0]

    def clear_intent(self, checkpoint_id):
        """Remove only the selected intent pointer after verified completion."""
        identifier(checkpoint_id)
        self._assert_lease()
        self._check_storage()
        current = self._pointer('intent.json')
        if current is None:
            return
        pointer, etag = current
        require(pointer['checkpoint_id'] == checkpoint_id, 'A different shutdown intent is active.')
        self._load(checkpoint_id, pointer['record'])
        self._assert_lease()
        self._bucket('delete-object', '--key', PREFIX + 'intent.json', '--if-match', etag)

    def load(self, checkpoint_id):
        identifier(checkpoint_id)
        self._check_storage()
        return self._load(checkpoint_id)[0]

    def artifact(self, checkpoint_id, name):
        identifier(checkpoint_id)
        basename(name)
        record = self.load(checkpoint_id)
        require(name in record['artifacts'], 'Artifact is not part of this checkpoint.')
        expected = record['artifacts'][name]
        return self._download(expected['key'], expected)[0]

    def publish(self, checkpoint_id, record, artifacts):
        return self._publish(checkpoint_id, record, artifacts, staging=False)

    def stage(self, checkpoint_id, record, artifacts):
        """Preserve pre-quiescence configuration without replacing latest data."""
        return self._publish(checkpoint_id, record, artifacts, staging=True)

    def _publish(self, checkpoint_id, record, artifacts, *, staging):
        identifier(checkpoint_id)
        self._source(record)
        require(isinstance(artifacts, dict) and bool(artifacts), 'Checkpoint artifacts are required.')
        for name, path in artifacts.items():
            basename(name)
            require(Path(path).is_file() and not Path(path).is_symlink(), 'Checkpoint input is not a regular file.')
        self._assert_lease()
        self._check_storage()
        pointer_name = 'intent.json' if staging else 'latest.json'
        current = self._pointer(pointer_name)
        if staging:
            require(current is None or current[0]['checkpoint_id'] == checkpoint_id,
                'An unfinished shutdown intent already exists; resume its original configuration.')
        completed = self._pointer() if staging else current
        previous = completed[0]['checkpoint_id'] if completed else None
        if completed:
            self._load(previous, completed[0]['record'])
        if staging:
            require(previous != checkpoint_id, 'A completed checkpoint cannot become a new shutdown intent.')
            if current:
                self._load(checkpoint_id, current[0]['record'])
        key = PREFIX + 'checkpoints/' + checkpoint_id + '/record.json'
        existing = self._optional_json(key, MAX_RECORD_BYTES)
        if existing:
            self._validate_record(checkpoint_id, existing[0])
            require(staging or previous == checkpoint_id or previous == existing[0].get('previous_checkpoint_id'),
                'A newer checkpoint exists; refusing to republish an older checkpoint.')
        result = dict(record, version=1, checkpoint_id=checkpoint_id, artifacts={},
            previous_checkpoint_id=existing[0].get('previous_checkpoint_id') if existing else previous)
        for name, path in artifacts.items():
            path = Path(path)
            result['artifacts'][name] = {'key': PREFIX + 'checkpoints/' + checkpoint_id + '/artifacts/' + name,
                'sha256': digest(path), 'size': path.stat().st_size}
        self._validate_record(checkpoint_id, result)
        require(existing is None or result == existing[0], 'Checkpoint identifier already contains different evidence.')
        for name, path in artifacts.items():
            self._assert_lease()
            expected = result['artifacts'][name]
            self._immutable(expected['key'], Path(path), expected)
        path = self._json_file(result, MAX_RECORD_BYTES)
        try:
            descriptor = self._immutable(key, path)
        finally:
            path.unlink(missing_ok=True)
        if current and current[0]['checkpoint_id'] == checkpoint_id:
            require(current[0]['record'] == descriptor, 'Latest checkpoint evidence changed.')
            return result
        self._assert_lease()
        self._check_storage()
        pointer = {'version': 1, 'checkpoint_id': checkpoint_id, 'record': descriptor}
        path = self._json_file(pointer, MAX_CONTROL_BYTES)
        try:
            expected, _ = self._put(PREFIX + pointer_name, path, current[1] if current else None)
            verified, _, _ = self._read_json(PREFIX + pointer_name, expected)
            require(verified == pointer, 'Latest checkpoint verification failed.')
        finally:
            path.unlink(missing_ok=True)
        return result

    def _phase(self, checkpoint_id):
        current = self._optional_json(PREFIX + 'checkpoints/' + checkpoint_id + '/phase.json')
        if current:
            value = current[0]
            require(value.get('checkpoint_id') == checkpoint_id and value.get('version') == 1
                and type(value.get('revision')) is int and value['revision'] > 0
                and isinstance(value.get('details'), dict), 'Invalid checkpoint phase journal.')
            basename(value.get('name'))
            timestamp = value.get('updated_at')
            require(type(timestamp) in (int, float) and math.isfinite(timestamp) and timestamp > 0,
                'Invalid checkpoint phase timestamp.')
        return current

    def read_phase(self, checkpoint_id):
        identifier(checkpoint_id)
        self._check_storage()
        current = self._phase(checkpoint_id)
        return current[0] if current else None

    def phase(self, checkpoint_id, name, details=None):
        identifier(checkpoint_id)
        basename(name)
        require(details is None or isinstance(details, dict), 'Phase details must be an object.')
        self._assert_lease()
        self._check_storage()
        current = self._phase(checkpoint_id)
        value = {'version': 1, 'checkpoint_id': checkpoint_id, 'name': name, 'details': details or {},
            'revision': current[0]['revision'] + 1 if current else 1, 'updated_at': time.time()}
        path = self._json_file(value, MAX_CONTROL_BYTES)
        key = PREFIX + 'checkpoints/' + checkpoint_id + '/phase.json'
        try:
            expected, _ = self._put(key, path, current[2] if current else None)
            verified, _, _ = self._read_json(key, expected)
            require(value == verified, 'Checkpoint phase verification failed.')
        finally:
            path.unlink(missing_ok=True)
        return value
