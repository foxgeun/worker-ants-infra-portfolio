"""Erase only database archives after an explicitly applied discard shutdown.

This module has no command-line entry point and never discovers its own AWS
credentials. The coordinator supplies Runtime.aws and the CheckpointStore whose
operation lock it already holds, after infrastructure destruction has succeeded.
Configuration checkpoints and Terraform state are never deletion candidates.
"""
from datetime import date
import re

from oneclick_store import ACCOUNT, REGION, BUCKET as STATE_BUCKET, PREFIX, CloudError, require

BACKUP_BUCKET = 'worker-ants-dev-123456789012-db-backups'
BACKUP_PREFIX = 'postgresql/'
CHECKPOINT_PREFIX = PREFIX + 'checkpoints/'
BACKUP_KEY = re.compile(r'postgresql/([0-9]{4})/([0-9]{2})/([0-9]{2})/[0-9a-f]{32}/(?:backup\.zip|complete\.json)')
DATABASE_KEY = re.compile(re.escape(CHECKPOINT_PREFIX) + r'[0-9a-f]{32}/artifacts/database\.zip')
SCOPES = ((BACKUP_BUCKET, BACKUP_PREFIX), (STATE_BUCKET, CHECKPOINT_PREFIX))


def _bucket(aws, bucket, operation, *args):
    require(bucket in (BACKUP_BUCKET, STATE_BUCKET), 'Database purge bucket is not allowed.')
    result = aws('s3api', operation, '--bucket', bucket, '--expected-bucket-owner', ACCOUNT, *args)
    require(isinstance(result, dict), 'Invalid S3 response during database purge.')
    return result


def _check_bucket(aws, bucket):
    require(_bucket(aws, bucket, 'get-bucket-location').get('LocationConstraint') == REGION,
            'Wrong database purge bucket region.')
    block = _bucket(aws, bucket, 'get-public-access-block').get('PublicAccessBlockConfiguration', {})
    require(all(block.get(k) is True for k in ('BlockPublicAcls', 'IgnorePublicAcls', 'BlockPublicPolicy', 'RestrictPublicBuckets')),
            'Database purge bucket public access must be fully blocked.')
    rules = _bucket(aws, bucket, 'get-bucket-ownership-controls').get('OwnershipControls', {}).get('Rules')
    require(rules == [{'ObjectOwnership': 'BucketOwnerEnforced'}], 'Database purge bucket ownership must be enforced.')
    rules = _bucket(aws, bucket, 'get-bucket-encryption').get('ServerSideEncryptionConfiguration', {}).get('Rules', [])
    require(len(rules) == 1 and rules[0].get('ApplyServerSideEncryptionByDefault', {}).get('SSEAlgorithm') == 'AES256',
            'Database purge bucket encryption mismatch.')
    versioning = _bucket(aws, bucket, 'get-bucket-versioning')
    require(versioning.get('Status') in (None, 'Enabled', 'Suspended'), 'Unknown database purge bucket versioning.')
    require(bucket != STATE_BUCKET or versioning.get('Status') == 'Enabled', 'Checkpoint bucket versioning must be enabled.')
    require(versioning.get('MFADelete') in (None, 'Disabled'), 'Database purge cannot bypass MFA delete.')
    try:
        policy = _bucket(aws, bucket, 'get-bucket-policy-status')
        require(policy.get('PolicyStatus', {}).get('IsPublic') is False, 'Database purge bucket policy is public or unknown.')
    except CloudError as error:
        if error.code != 'NoSuchBucketPolicy':
            raise


def _selected(bucket, prefix, key):
    require(isinstance(key, str) and key.startswith(prefix), 'S3 listing returned a key outside the purge inventory prefix.')
    if bucket == BACKUP_BUCKET:
        match = BACKUP_KEY.fullmatch(key)
        require(match is not None, 'Unexpected key in the PostgreSQL backup prefix; database purge stopped.')
        try:
            date(*map(int, match.groups()))
        except ValueError:
            raise ValueError('Unexpected date in the PostgreSQL backup prefix; database purge stopped.') from None
        return True
    # Checkpoint records, phases, kubernetes.json and all other keys are retained,
    # including keys resembling an archive but not exactly matching this grammar.
    return DATABASE_KEY.fullmatch(key) is not None


def _listing(aws, bucket, prefix, operation):
    # Runtime.aws uses the CLI's automatic JSON pagination. Never request a
    # delimiter, --max-items or --no-paginate: all versions must be inventoried.
    result = _bucket(aws, bucket, operation, '--prefix', prefix)
    require(result.get('IsTruncated', False) is False and not any(result.get(k) for k in
            ('NextToken', 'NextKeyMarker', 'NextVersionIdMarker', 'NextContinuationToken', 'CommonPrefixes')),
            'Incomplete S3 listing; database purge requires every page.')
    require(result.get('Name', bucket) == bucket and result.get('Prefix', prefix) == prefix
            and result.get('EncodingType') is None, 'S3 listing scope or encoding mismatch.')
    return result


def _entries(result, field):
    values = result.get(field, [])
    require(isinstance(values, list) and all(isinstance(value, dict) for value in values), 'Malformed S3 object listing.')
    return values


def _inventory(aws, bucket, prefix):
    result = _listing(aws, bucket, prefix, 'list-object-versions')
    items, seen, latest = [], set(), {}
    for field, marker in (('Versions', False), ('DeleteMarkers', True)):
        for entry in _entries(result, field):
            key = entry.get('Key')
            if not _selected(bucket, prefix, key):
                continue
            version = entry.get('VersionId')
            require(isinstance(version, str) and 0 < len(version.encode('utf-8')) <= 1024,
                    'Missing or invalid exact S3 version identifier.')
            identity = (key, version)
            require(identity not in seen, 'Duplicate S3 object version in purge inventory.')
            seen.add(identity)
            size = 0 if marker else entry.get('Size')
            require(type(size) is int and size >= 0, 'Invalid archive size in S3 listing.')
            require(type(entry.get('IsLatest')) is bool, 'Missing current-version evidence in S3 listing.')
            if entry['IsLatest']:
                require(key not in latest, 'Ambiguous current S3 object version.')
                latest[key] = None if marker else size
            items.append({'Key': key, 'VersionId': version, 'size': size, 'marker': marker})

    # Independently check visible objects too: an omitted unversioned/null object
    # must not make a version-only listing falsely appear empty or complete.
    current = _listing(aws, bucket, prefix, 'list-objects-v2')
    visible = {}
    for entry in _entries(current, 'Contents'):
        key = entry.get('Key')
        if not _selected(bucket, prefix, key):
            continue
        size = entry.get('Size')
        require(type(size) is int and size >= 0 and key not in visible, 'Invalid current-object listing.')
        visible[key] = size
    require(visible == {key: size for key, size in latest.items() if size is not None},
            'Current objects and exact version inventory differ; retry after archive writers stop.')
    return items


def _delete_batch(aws, store, bucket, batch):
    store._assert_lease()
    objects = [{'Key': item['Key'], 'VersionId': item['VersionId']} for item in batch]
    # Even null versions have an explicit VersionId. A key-only DELETE would
    # leave historical data behind and can create a fresh delete marker.
    # A protected JSON file also avoids the Windows command-line length limit.
    path = store._json_file({'Objects': objects, 'Quiet': False}, 2 * 1024 * 1024)
    try:
        result = _bucket(aws, bucket, 'delete-objects', '--delete', 'file://' + str(path))
    finally:
        path.unlink(missing_ok=True)
    errors = result.get('Errors', [])
    require(isinstance(errors, list), 'Malformed S3 deletion errors.')
    if errors:
        # Raw messages may contain private metadata. Preserve failure semantics
        # without logging AWS diagnostics or treating a partial batch as success.
        raise CloudError('S3 database archive deletion was incomplete; retry after resolving its errors.', code='PartialDelete')
    deleted = _entries(result, 'Deleted')
    confirmed = [(entry.get('Key'), entry.get('VersionId')) for entry in deleted]
    expected = {(item['Key'], item['VersionId']) for item in batch}
    require(len(confirmed) == len(expected) and set(confirmed) == expected,
            'S3 did not confirm every exact archive version deletion.')


def purge_database_data(aws, store):
    """Purge the two fixed archive scopes, requiring an already-held store lock.

    Return counts and total object-version bytes only after both scopes verify
    empty. Failures propagate; a caller may safely retry and re-inventory what
    remains. Old checkpoint records remain historical metadata, while the
    coordinator must publish/select configuration-only discard checkpoints.
    """
    store._assert_lease()
    require(aws == store.aws, 'Database purge and checkpoint lock must use the same AWS adapter.')
    require(aws('sts', 'get-caller-identity').get('Account') == ACCOUNT, 'Wrong AWS account.')
    for bucket, _ in SCOPES:
        _check_bucket(aws, bucket)
    # Validate both complete inventories before the first irreversible request.
    inventories = [(bucket, _inventory(aws, bucket, prefix)) for bucket, prefix in SCOPES]
    counts = {'deleted_versions': 0, 'deleted_markers': 0, 'deleted_bytes': 0}
    for bucket, items in inventories:
        for start in range(0, len(items), 1000):
            batch = items[start:start + 1000]
            _delete_batch(aws, store, bucket, batch)
            for item in batch:
                counts['deleted_markers' if item['marker'] else 'deleted_versions'] += 1
                counts['deleted_bytes'] += item['size']
    store._assert_lease()
    for bucket, prefix in SCOPES:
        require(not _inventory(aws, bucket, prefix), 'Database archives remain after purge; shutdown is incomplete.')
    store._assert_lease()
    return counts
