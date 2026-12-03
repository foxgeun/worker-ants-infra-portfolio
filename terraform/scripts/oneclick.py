"""Team Seoul lifecycle coordinator. No mutation on import or --plan-only."""
import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import time
import uuid

DATABASE_SCRIPTS = Path(__file__).resolve().parents[2] / 'database/scripts'
sys.path.insert(0, str(DATABASE_SCRIPTS))
from rds_backup import ACCOUNT, REGION, CLUSTER, DATABASE, Backup, require, save
from rds_archive import pack_backup, unpack_backup, private_directory
from rds_connect import RemoteSession, validate_inputs
from rds_shutdown import make_gate
from rds_power import Controller as PowerController


def cluster_identity(cluster):
    if cluster is None:
        return None
    return {'endpoint': cluster['endpoint'], 'created_at': str(cluster['createdAt']),
            'vpc_id': cluster['resourcesVpcConfig']['vpcId']}


class OneClick:
    """Ordering and recovery decisions, independent of transport and Terraform."""
    def __init__(self, runtime, store):
        self.r, self.store = runtime, store

    def destroy(self, plan_only=False):
        r = self.r
        r.identity()
        cluster, db = r.cluster(), r.database()
        previous = self.store.latest()
        if plan_only:
            if cluster:
                bundle = r.inspect(cluster)
                r.check_volumes(bundle)
            r.images()
            r.terraform('preview-destroy', plan_only=True)
            return {'preview': True, 'checkpoint': previous and previous['checkpoint_id']}
        old_phase = self.store.read_phase(previous['checkpoint_id']) if previous else None
        if previous and old_phase and old_phase['name'] in ('cleanup-complete','destroyed') and db is None:
            # The DB is already gone and a completed preservation/cleanup gate is
            # durable. Do not require a bastion that the preceding run deleted.
            bundle = r.read_bundle(self.store.artifact(previous['checkpoint_id'], 'kubernetes.json'))
            r.verify(previous, bundle)
            if r.network_exists(previous):
                r.terraform('destroy', checkpoint=previous['checkpoint_id'])
            require(r.cluster() is None and r.database() is None, 'Residual infrastructure deletion has not finished.')
            r.check_volumes(bundle, detached=True)
            r.images(previous['images'])
            self.store.phase(previous['checkpoint_id'], 'destroyed')
            return {'completed':True,'checkpoint':previous['checkpoint_id'],'resumed_deletion':True}
        require(cluster is not None, 'EKS is absent. A partially deleted environment needs its remaining Terraform stages inspected; no new shutdown checkpoint was created.')
        intent = self.store.intent()
        if intent:
            require(intent['source']['endpoint'] == cluster['endpoint'] and
                    intent['source']['db_resource_id'] == (db and db['DbiResourceId']),
                    'An unfinished preservation intent belongs to different resources. Inspect it before proceeding.')
        # A retry must retain the pre-quiescence desired replicas and GitOps settings.
        reuse = bool(previous and previous['source']['endpoint'] == cluster['endpoint'] and
                     old_phase and old_phase['name'] not in ('restored', 'destroyed'))
        if intent:
            bundle = r.read_bundle(self.store.artifact(intent['checkpoint_id'], 'kubernetes.json'))
        elif reuse:
            bundle = r.read_bundle(self.store.artifact(previous['checkpoint_id'], 'kubernetes.json'))
        else:
            bundle = r.inspect(cluster)
        r.check_volumes(bundle)
        images = r.images()
        if previous and not db and previous['source'].get('db_resource_id'):
            require(reuse, 'Project DB is missing without a matching interrupted shutdown; refusing to publish a data-free replacement checkpoint.')
        handoffs = r.handoffs()
        source = dict(account=ACCOUNT, region=REGION, cluster=CLUSTER,
                      cluster_created_at=str(cluster['createdAt']), endpoint=cluster['endpoint'],
                      vpc_id=cluster['resourcesVpcConfig']['vpcId'], db_resource_id=db and db['DbiResourceId'])
        record = dict(source=source, volumes=bundle['volumes'], images=images,
                      network_handoff=handoffs['network'], eks_handoff=handoffs['eks'])
        if not intent:
            intent = self.store.stage(uuid.uuid4().hex, record, {'kubernetes.json':r.write_bundle(bundle)})
        # Original desired state is durable BEFORE quiesce/backup can fail.
        r.remote('quiesce', cluster, bundle)
        r.remote('protect', cluster, bundle)
        # Controller termination may take many minutes. Durable original config
        # and retained EBS already exist; RDS itself remains untouched here.
        r.remote('cleanup-loadbalancers', cluster, bundle)
        r.remote('cleanup-nodes', cluster, bundle)
        r.cleanup_aws(record)
        if db:
            r.start_db(db, cluster)
            backup = r.backup()
            require(backup['source']['resource_id'] == db['DbiResourceId'], 'DB was replaced before backup.')
        else:
            backup = None
        ident = uuid.uuid4().hex
        artifacts = {'kubernetes.json': r.write_bundle(bundle)}
        record['intent_id'] = intent['checkpoint_id']
        if backup:
            artifacts['database.zip'] = backup['archive']
            record.update(db_backup_run_id=backup['run_id'], db_backup_source=backup['source'])
        elif reuse and 'database.zip' in previous['artifacts']:
            artifacts['database.zip'] = self.store.artifact(previous['checkpoint_id'], 'database.zip')
            record.update(db_backup_run_id=previous['db_backup_run_id'], db_backup_source=previous['db_backup_source'])
            record['source']['db_resource_id'] = previous['source']['db_resource_id']
        record = self.store.publish(ident, record, artifacts)
        self.store.phase(ident, 'preserved')
        self.store.clear_intent(intent['checkpoint_id'])
        r.verify(record, bundle)
        self.store.phase(ident, 'cleanup-complete')
        r.terraform('destroy', checkpoint=ident,
                    backup_run=backup and backup['run_id'], backup_receipt=backup and backup['receipt'])
        require(r.cluster() is None and r.database() is None, 'Terraform returned but EKS or DB remains. Completion was not recorded.')
        r.check_volumes(bundle, detached=True)
        r.images(images)
        self.store.phase(ident, 'destroyed')
        return {'completed': True, 'checkpoint': ident, 'retained_volumes': len(bundle['volumes'])}

    def deploy(self, plan_only=False):
        r = self.r
        r.identity()
        record = self.store.latest()
        cluster, db = r.cluster(), r.database()
        intent = self.store.intent()
        if intent and (not record or record.get('intent_id') != intent['checkpoint_id']):
            # Backup never completed: only undo quiescence against the exact intact
            # source. Do not create a blank DB or replay an older completed backup.
            require(cluster and cluster['endpoint'] == intent['source']['endpoint'] and
                    (db and db['DbiResourceId']) == intent['source']['db_resource_id'],
                    'Unfinished shutdown has no completed DB backup; the original cluster and original DB presence/identity must match.')
            bundle = r.read_bundle(self.store.artifact(intent['checkpoint_id'], 'kubernetes.json'))
            r.check_volumes(bundle)
            r.images(intent['images'])
            if plan_only: return {'preview':True, 'resume_intact_source':True}
            r.terraform('base')
            if db: r.start_db(db, cluster)
            r.remote('restore-config', cluster, bundle, network_replacements=r.replacements(intent))
            if db: r.terraform('db')
            r.remote('resume', cluster, bundle)
            r.finish(intent)
            restored = self.store.publish(uuid.uuid4().hex, dict(intent, intent_id=intent['checkpoint_id']),
                                          {'kubernetes.json':r.write_bundle(bundle)})
            self.store.phase(restored['checkpoint_id'], 'restored', {'target_cluster':cluster_identity(cluster),
                'db_resource_id':db and db['DbiResourceId'], 'completed':['restored']})
            self.store.clear_intent(intent['checkpoint_id'])
            return {'completed':True, 'resumed_intact_source':True}
        journal = self.store.read_phase(record['checkpoint_id']) if record else None
        progress = dict((journal or {}).get('details') or {})
        done = list(progress.get('completed', []))
        expected_db = progress.get('db_resource_id') or (record and record['source'].get('db_resource_id'))
        if record and db:
            require(db['DbiResourceId'] == expected_db, 'Existing DB is not the saved source or a verified restore destination. It will not be overwritten; inspect an interrupted DB creation/restore.')
        if record and cluster and progress.get('target_cluster'):
            require(cluster_identity(cluster) == progress['target_cluster'], 'EKS differs from the recorded restore destination.')
        if plan_only:
            if record:
                bundle = r.read_bundle(self.store.artifact(record['checkpoint_id'], 'kubernetes.json'))
                r.check_volumes(bundle)
                r.images(record['images'])
            r.terraform('base', plan_only=True)
            return {'preview': True, 'checkpoint': record and record['checkpoint_id'], 'database_restore_required': bool(record and not db)}
        if not record:
            original_cluster = cluster
            r.terraform('base')
            cluster = r.cluster()
            if db:
                require(original_cluster and cluster_identity(original_cluster) == cluster_identity(cluster),
                        'Existing DB has no matching original EKS preservation record; inspect reconnection before proceeding.')
                r.start_db(db, cluster)
                # An already running environment has no recovery to perform. Do
                # not run account preparation that requires stopping its apps.
                return {'completed':True,'existing_environment':True,'database_started':True,'workloads_replayed':False}
            r.terraform('db')
            return {'completed': True, 'first_deployment': True, 'workloads_restored': False}
        ident = record['checkpoint_id']
        bundle = r.read_bundle(self.store.artifact(ident, 'kubernetes.json'))
        r.check_volumes(bundle)
        r.images(record['images'])
        # Idempotent normal deploy must not replay old Secrets/replicas over newer releases.
        if journal and journal['name'] == 'restored':
            require(cluster is not None and (db is not None or expected_db is None), 'Previously restored resources disappeared outside this lifecycle. Inspect before replaying an old checkpoint.')
            r.terraform('base')
            if db: r.start_db(db, cluster)
            r.finish(record)
            if intent and record.get('intent_id') == intent['checkpoint_id']:
                self.store.clear_intent(intent['checkpoint_id'])
            return {'completed': True, 'already_restored': True, 'checkpoint': ident}
        def step(name):
            if name not in done: done.append(name)
            progress['completed'] = list(done)
            self.store.phase(ident, name, progress)
        if 'base-restored' not in done:
            self.store.phase(ident, 'restoring-base', progress)
            r.terraform('base')
            cluster = r.cluster()
            require(cluster is not None, 'Base apply did not create an active EKS.')
            progress['target_cluster'] = cluster_identity(cluster)
            step('base-restored')
        cluster = r.cluster()
        require(cluster_identity(cluster) == progress['target_cluster'], 'Restore destination changed.')
        if 'storage-restored' not in done:
            r.remote('restore-storage', cluster, bundle)
            step('storage-restored')
        if 'configuration-restored' not in done:
            r.remote('restore-config', cluster, bundle, network_replacements=r.replacements(record), reset_database_secrets=r.database() is None)
            step('configuration-restored')
        if 'database-restored' not in done:
            db = r.database()
            if db:
                require(db['DbiResourceId'] == expected_db, 'Refusing to overwrite an unverified existing DB after an interrupted restore.')
                r.start_db(db, cluster)
                r.terraform('db')
            else:
                if record['source'].get('db_resource_id'):
                    require('database.zip' in record['artifacts'], 'No saved DB data exists; refusing to silently create an empty replacement DB.')
                    receipt = r.unpack(self.store.artifact(ident, 'database.zip'))
                    r.terraform('db', receipt=receipt, require_new=True)
                else:
                    # Explicitly DB-free source: restore its original scope.
                    progress['db_resource_id'] = None
                    step('database-restored')
            db = r.database()
            require((not record['source'].get('db_resource_id') and db is None) or
                    (db is not None and db['DBInstanceStatus'] == 'available'), 'Database restore did not finish.')
            progress['db_resource_id'] = db and db['DbiResourceId']
            step('database-restored')
        resumed = r.remote('resume', cluster, bundle, network_replacements=r.replacements(record))
        r.finish(record)
        step('restored')
        if intent and record.get('intent_id') == intent['checkpoint_id']:
            self.store.clear_intent(intent['checkpoint_id'])
        return {'completed': True, 'checkpoint': ident, 'database_restored': bool(record['source'].get('db_resource_id')),
                'previously_unready_workloads':resumed.get('previously_unready',[])}


class Runtime(Backup):
    def __init__(self, args, directory):
        settings_path = args.settings or DATABASE_SCRIPTS.parent / '.local/rds-backup/settings.json'
        settings = validate_inputs(settings_path, image=args.image)
        super().__init__(args.profile, settings, directory)
        for name in ('AWS_CONFIG_FILE','AWS_SHARED_CREDENTIALS_FILE'):
            if self.env.get(name) == '': self.env.pop(name)
        self.args, self.directory, self.settings_path = args, Path(directory), Path(settings_path).resolve()
        self.source_root = Path(args.source_root).resolve()
        self.image = args.image or settings.get('verification_image') or self.verification_image()

    def aws(self, *args):
        from oneclick_store import CloudError
        command = [self.aws_exe, *map(str, args), '--profile', self.profile, '--region', REGION, '--output', 'json', '--no-cli-pager']
        result = subprocess.run(command, capture_output=True, env=self.env, timeout=180,
                                creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0))
        if result.returncode:
            # Never include raw AWS diagnostics: they can echo request/file contents.
            match = re.search(rb'An error occurred \(([^)]+)\)', result.stderr)
            code = match.group(1).decode('ascii', errors='replace') if match else 'CLIError'
            raise CloudError('AWS ' + str(args[0]) + '/' + str(args[1]) + ' failed (' + code + ').', code=code)
        return json.loads(result.stdout) if result.stdout.strip() else {}

    def identity(self):
        require(self.aws('sts', 'get-caller-identity')['Account'] == ACCOUNT, 'Wrong AWS account.')

    def cluster(self):
        from oneclick_store import CloudError
        try:
            cluster = self.aws('eks', 'describe-cluster', '--name', CLUSTER)['cluster']
        except CloudError as error:
            if error.code == 'ResourceNotFoundException': return None
            raise
        require(cluster['arn'] == f'arn:aws:eks:{REGION}:{ACCOUNT}:cluster/{CLUSTER}' and cluster['status'] == 'ACTIVE', 'Expected the active team Seoul EKS cluster.')
        return cluster

    def database(self):
        from oneclick_store import CloudError
        try:
            items = self.aws('rds', 'describe-db-instances', '--db-instance-identifier', DATABASE)['DBInstances']
        except CloudError as error:
            if error.code == 'DBInstanceNotFound': return None
            raise
        require(len(items) == 1, 'Expected one project DB.')
        db = items[0]
        require(db['DBInstanceArn'] == f'arn:aws:rds:{REGION}:{ACCOUNT}:db:{DATABASE}' and db['Engine'] == 'postgres' and
                db['PubliclyAccessible'] is False and db['DBName'] == 'app', 'Unexpected project DB identity.')
        return db

    def remote(self, action, cluster, bundle=None, **kwargs):
        require(cluster == self.cluster(), 'EKS changed before the Kubernetes operation.')
        request = dict(action=action, endpoint=cluster['endpoint'], **kwargs)
        if bundle is not None: request['bundle'] = bundle
        worker = Path(__file__).with_name('oneclick_kube.py').read_text(encoding='utf-8')
        # Source and request bytes only travel on encrypted SSH stdin. No SSM secret output.
        program = ('import json\nnamespace={"__name__":"oneclick_remote"}\n'
                   'exec(compile(' + repr(worker) + ',"oneclick_kube.py","exec"),namespace)\n'
                   'try:\n result=namespace["handle"](json.loads(' + repr(json.dumps(request)) + '))\n'
                   'except namespace["SafetyError"] as error:\n result={"ok":False,"error":str(error)}\n'
                   'except Exception:\n result={"ok":False,"error":"Kubernetes worker failed; private output withheld"}\n'
                   'print(json.dumps(result))\n')
        with RemoteSession(self, {'vpc_id': cluster['resourcesVpcConfig']['vpcId']}, cluster) as remote:
            raw = self.command([*remote.ssh, 'python3 -'], data=program.encode('utf-8'), timeout=1800)
        result = json.loads(raw)
        require(result.get('ok') is True, 'Kubernetes stage ' + action + ': ' + result.get('error', 'did not complete'))
        return result

    def inspect(self, cluster):
        return self.remote('inspect', cluster)['bundle']

    def write_bundle(self, bundle):
        file = self.directory / ('kubernetes-' + uuid.uuid4().hex + '.json')
        save(file, bundle)
        return file

    def read_bundle(self, file):
        bundle = json.loads(Path(file).read_text(encoding='utf-8'))
        require(isinstance(bundle.get('volumes'), list) and isinstance(bundle.get('resources'), list), 'Incomplete Kubernetes checkpoint.')
        return bundle

    def check_volumes(self, bundle, detached=False):
        volumes = bundle['volumes']
        ids = [v['volume_id'] for v in volumes]
        require(len(set(ids)) == len(ids) and all(re.fullmatch(r'vol-[0-9a-f]+', v) for v in ids), 'Ambiguous EBS volume identities.')
        if not ids: return
        live = self.aws('ec2', 'describe-volumes', '--volume-ids', *ids)['Volumes']
        require({v['VolumeId'] for v in live} == set(ids), 'A retained EBS volume is missing.')
        by_id = {v['VolumeId']:v for v in live}
        for volume in volumes:
            current = by_id[volume['volume_id']]
            require(current['AvailabilityZone'] == volume['zone'] and current['State'] in ('available', 'in-use'), 'EBS AZ or state differs from preserved PVC.')
            if detached:
                require(current['State'] == 'available' and not current.get('Attachments'), 'Retained EBS is still attached after deletion.')
            for attachment in current.get('Attachments', []):
                require(attachment.get('DeleteOnTermination') is False,
                        'A retained disk must explicitly disable deletion on instance termination.')

    def images(self, expected=None):
        from oneclick_store import CloudError
        result = {}
        for name in ('ant-ai', 'ant-backend', 'ant-frontend'):
            repo = self.aws('ecr', 'describe-repositories', '--repository-names', name)['repositories']
            require(len(repo) == 1 and repo[0]['registryId'] == ACCOUNT, 'Wrong ECR repository owner.')
            try:
                self.aws('ecr', 'get-lifecycle-policy', '--repository-name', name)
            except CloudError as error:
                if error.code != 'LifecyclePolicyNotFoundException': raise
            else:
                raise ValueError('ECR has an image expiration policy. Review it before promising retained images.')
            result[name] = sorted({i['imageDigest'] for i in self.aws('ecr', 'list-images', '--repository-name', name)['imageIds']})
            if expected:
                require(set(expected.get(name, [])) <= set(result[name]), 'Previously retained ECR images are missing: ' + name)
        return result

    def check_discarded_volumes(self,bundle,wait=False):
        ids=[v['volume_id'] for v in bundle['volumes']]
        require(len(set(ids))==len(ids) and all(re.fullmatch(r'vol-[0-9a-f]+',v) for v in ids),
                'Ambiguous disposable EBS identities.')
        if not ids:return
        deadline=time.monotonic()+(600 if wait else 0)
        while True:
            live=self.aws('ec2','describe-volumes','--filters','Name=volume-id,Values='+','.join(ids))['Volumes']
            require(all(v['VolumeId'] in ids for v in live),'Unexpected volume returned during deletion verification.')
            if not live:return
            require(wait and time.monotonic()<deadline,
                    'Captured EBS data disks still exist; no deletion completion was recorded.')
            print('Waiting for CSI to finish deleting the captured data disks...',flush=True)
            time.sleep(10)

    def verify_discard(self,record,bundle):
        require(record.get('data_policy')=='discard' and set(record['artifacts'])=={'kubernetes.json'},
                'This is not a configuration-only disposable checkpoint.')
        source=record['source']
        cluster,db=self.cluster(),self.database()
        require(cluster is None or cluster_identity(cluster)=={
            'endpoint':source['endpoint'],'created_at':source['cluster_created_at'],'vpc_id':source['vpc_id']},
            'Disposable checkpoint belongs to a different EKS incarnation.')
        self.check_discarded_volumes(bundle)
        self.images(record['images'])
        bastions=self.aws('ec2','describe-instances','--filters','Name=vpc-id,Values='+source['vpc_id'],
            'Name=tag:Name,Values='+CLUSTER+'-management','Name=instance-state-name,Values=running')['Reservations']
        if cluster and any(row['Instances'] for row in bastions):
            self.remote('verify-discarded',cluster,bundle,require_clean=True)
        else:
            require(db is None,'DB still exists without its verified EKS/bastion access; deletion blocked.')
        self.cleanup_aws(record)
        if db:require(db['DbiResourceId']==source['db_resource_id'],'Live DB differs from the disposable deletion source.')

    def purge_data(self,store):
        from oneclick_purge import purge_database_data
        require(self.database() is None,'DB data backups are purged only after project DB deletion.')
        return purge_database_data(self.aws,store)

    def handoffs(self):
        output = {}
        for name, stack in (('network','01-network'), ('eks','02-eks')):
            # Read exact remote state, not potentially stale .terraform output or a different checkout.
            file = self.directory / (stack + '-' + uuid.uuid4().hex + '.json')
            self.aws('s3api', 'get-object', '--bucket', f'worker-ants-dev-{ACCOUNT}-tfstate', '--expected-bucket-owner', ACCOUNT,
                     '--key', 'stacks/' + stack + '/terraform.tfstate', str(file))
            state = json.loads(file.read_text(encoding='utf-8'))
            output[name] = state['outputs']['handoff']['value']
        require(output['network']['region'] == REGION and output['eks']['cluster_name'] == CLUSTER, 'Unexpected remote state handoffs.')
        return output

    def replacements(self, record):
        new = self.handoffs()
        result = {}
        def visit(old, current):
            if isinstance(old, dict) and isinstance(current, dict):
                for key in old.keys() & current.keys(): visit(old[key], current[key])
            elif isinstance(old, str) and isinstance(current, str) and old != current and (old.startswith(('vpc-', 'subnet-', 'sg-', 'https://'))):
                result[old] = current
        visit(record['network_handoff'], new['network'])
        visit(record['eks_handoff'], new['eks'])
        return result

    def start_db(self, db, cluster):
        target = dict(account_id=ACCOUNT, region=REGION, identifier=DATABASE, vpc_id=cluster['resourcesVpcConfig']['vpcId'])
        PowerController(self.aws, target, emit=lambda value: print(value, flush=True)).execute('start', apply=True)
        require(self.database()['DbiResourceId'] == db['DbiResourceId'], 'DB changed while starting.')

    def backup(self):
        run_id = uuid.uuid4().hex
        gate = make_gate(self.profile, self.settings, self.directory / 'backups')
        receipt = gate.prepare(run_id)
        record = gate.verify(receipt, run_id)
        archive = self.directory / (run_id + '.zip')
        pack_backup(receipt, archive)
        unpack_backup(archive, self.directory / (run_id + '-verified'))
        return dict(run_id=run_id, receipt=str(receipt), archive=archive, source=record['source'])

    def unpack(self, file):
        return unpack_backup(file, self.directory / ('restored-' + uuid.uuid4().hex))

    def cleanup_aws(self, record):
        vpc = record['source']['vpc_id']
        # Generated managed-nodegroup names are not stable across reconstruction.
        # Resolve exact current groups from EKS instead of treating a name prefix as ownership.
        managed_groups = set()
        groups = self.aws('eks', 'list-nodegroups', '--cluster-name', CLUSTER)['nodegroups'] if self.cluster() else []
        for name in groups:
            group = self.aws('eks', 'describe-nodegroup', '--cluster-name', CLUSTER, '--nodegroup-name', name)['nodegroup']
            require(group['clusterName'] == CLUSTER, 'Node group belongs to another cluster.')
            managed_groups.add(group['nodegroupName'])
        deadline = time.monotonic() + 900
        while True:
            lbs = [lb for lb in self.aws('elbv2', 'describe-load-balancers')['LoadBalancers'] if lb.get('VpcId') == vpc]
            classic = [lb for lb in self.aws('elb', 'describe-load-balancers')['LoadBalancerDescriptions'] if lb.get('VPCId') == vpc]
            instances = [i for row in self.aws('ec2', 'describe-instances', '--filters', 'Name=vpc-id,Values=' + vpc,
                         'Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down')['Reservations'] for i in row['Instances']]
            unexpected = []
            for instance in instances:
                tags = {t['Key']:t['Value'] for t in instance.get('Tags', [])}
                is_system = tags.get('eks:cluster-name') == CLUSTER and tags.get('eks:nodegroup-name') in managed_groups
                is_bastion = tags.get('Name') == CLUSTER + '-management' and instance.get('IamInstanceProfile',{}).get('Arn') == f'arn:aws:iam::{ACCOUNT}:instance-profile/bastion-eks-profile'
                if not (is_system or is_bastion): unexpected.append(instance['InstanceId'])
            if not lbs and not classic and not unexpected: return
            require(time.monotonic() < deadline, 'Load balancers or dynamic/unmanaged EC2 still use the VPC; Terraform deletion blocked.')
            print('Waiting for controller-owned load balancers and dynamic nodes to finish deletion...', flush=True)
            time.sleep(15)

    def verify(self, record, bundle):
        cluster = self.cluster()
        db = self.database()
        require(cluster is None or (cluster['endpoint'] == record['source']['endpoint'] and
                str(cluster['createdAt']) == record['source']['cluster_created_at'] and
                cluster['resourcesVpcConfig']['vpcId'] == record['source']['vpc_id']), 'Checkpoint belongs to a different EKS incarnation.')
        self.check_volumes(bundle)
        self.images(record['images'])
        bastions = self.aws('ec2','describe-instances','--filters','Name=vpc-id,Values='+record['source']['vpc_id'],
                    'Name=tag:Name,Values='+CLUSTER+'-management','Name=instance-state-name,Values=running')['Reservations']
        if cluster and any(row['Instances'] for row in bastions):
            self.remote('verify', cluster, bundle, require_clean=True)
        else:
            require(db is None, 'DB still exists without its verified EKS/bastion access; deletion blocked.')
        self.cleanup_aws(record)
        if db:
            require(db['DbiResourceId'] == record['source']['db_resource_id'] and 'database.zip' in record['artifacts'], 'Live DB differs from the preserved source.')

    def network_exists(self, record):
        from oneclick_store import CloudError
        try:
            rows = self.aws('ec2','describe-vpcs','--vpc-ids',record['source']['vpc_id'])['Vpcs']
        except CloudError as error:
            if error.code == 'InvalidVpcID.NotFound': return False
            raise
        require(len(rows)==1 and rows[0]['VpcId']==record['source']['vpc_id'], 'Unexpected residual VPC.')
        return True

    def terraform(self, phase, **kwargs):
        require(self.args.powershell and Path(self.args.powershell).is_file(), 'Current PowerShell runtime is required.')
        args = [self.args.powershell, '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
                str(Path(__file__).with_name('Invoke-OneClickPhase.ps1')), '-Phase', phase,
                '-SourceRoot', str(self.source_root), '-Profile', self.profile, '-Settings', str(self.settings_path)]
        if self.image: args += ['-Image', self.image]
        for key, flag in (('checkpoint','Checkpoint'),('backup_run','BackupRun'),('backup_receipt','BackupReceipt'),('receipt','Receipt')):
            if kwargs.get(key): args += ['-' + flag, str(kwargs[key])]
        if kwargs.get('require_new'): args += ['-RequireNewDatabase']
        if kwargs.get('discard_data'): args += ['-DiscardData']
        if kwargs.get('plan_only'): args += ['-PlanOnly']
        # Inherit console for secure hidden password prompts; never capture/print env credentials.
        process = subprocess.run(args, env=self.env)
        require(process.returncode == 0, 'Terraform phase failed: ' + phase + '. Workloads remain paused; inspect the preserved checkpoint before retrying.')

    def finish(self, record):
        self.check_volumes({'volumes':record['volumes']})
        self.images(record['images'])
        for name in ('aws-ebs-csi-driver','vpc-cni','eks-pod-identity-agent','coredns','kube-proxy'):
            addon=self.aws('eks','describe-addon','--cluster-name',CLUSTER,'--addon-name',name)['addon']
            require(addon['status']=='ACTIVE' and not addon.get('health',{}).get('issues'), 'An EKS core add-on is not healthy: '+name)


def main():
    from oneclick_store import CheckpointStore, CloudError
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('deploy','destroy','verify-destroy'))
    parser.add_argument('--source-root', type=Path, required=True)
    parser.add_argument('--profile', default='eks-seoul')
    parser.add_argument('--settings', type=Path)
    parser.add_argument('--image')
    parser.add_argument('--powershell')
    parser.add_argument('--checkpoint')
    parser.add_argument('--backup-run')
    parser.add_argument('--backup-receipt', type=Path)
    parser.add_argument('--discard-data', action='store_true',help='Verify the exact disposable deletion checkpoint (internal phase only)')
    parser.add_argument('--plan-only', action='store_true')
    args = parser.parse_args()
    try:
        require(not args.discard_data or args.action=='verify-destroy','Discard-data verification is only valid for the internal verification phase.')
        directory = args.source_root / '.local/oneclick' / uuid.uuid4().hex
        private_directory(directory)
        runtime = Runtime(args, directory)
        store = CheckpointStore(runtime.aws, directory / 'store')
        if args.action == 'verify-destroy':
            require(bool(re.fullmatch(r'[0-9a-f]{32}', args.checkpoint or '')), 'Exact checkpoint ID required.')
            runtime.identity()
            record = store.load(args.checkpoint)
            latest = store.latest()
            require(latest and latest['checkpoint_id'] == args.checkpoint, 'Shutdown checkpoint is no longer current.')
            require((store.read_phase(args.checkpoint) or {}).get('name') in ('cleanup-complete','destroyed'), 'Controller cleanup has not completed.')
            bundle=runtime.read_bundle(store.artifact(args.checkpoint,'kubernetes.json'))
            if args.discard_data:
                require(args.backup_run is None and args.backup_receipt is None,'Disposable deletion must not carry a data backup receipt.')
                runtime.verify_discard(record,bundle)
            else:
                require(record.get('data_policy')!='discard','Disposable deletion requires explicit matching phase verification.')
                runtime.verify(record,bundle)
            if runtime.database() and not args.discard_data:
                require(args.backup_run == record.get('db_backup_run_id') and args.backup_receipt is not None, 'Fresh backup gate does not belong to the durable checkpoint.')
                fresh = make_gate(args.profile, runtime.settings, directory / 'verify-backup').verify(args.backup_receipt, args.backup_run)
                archived = runtime.unpack(store.artifact(args.checkpoint, 'database.zip'))
                portable = json.loads(archived.read_text(encoding='utf-8'))
                require(all(fresh[k] == portable[k] for k in ('run_id','source','archive_sha256','manifest_sha256','completed_at')), 'Durable backup differs from the fresh deletion receipt.')
            print('Durable checkpoint and live storage/controller identities verified.')
            return 0
        from oneclick_disposable import DisposableOneClick
        flow = DisposableOneClick(runtime, store)
        if args.plan_only:
            result = getattr(flow, args.action)(plan_only=True)
        else:
            with store.lock(uuid.uuid4().hex):
                result = getattr(flow, args.action)()
        print(json.dumps(result, indent=2))
        return 0
    except Exception as error:
        # Kubernetes bundles and subprocess stdout can include credentials: never stringify unknown exceptions.
        safe = str(error) if isinstance(error, (ValueError, CloudError)) else type(error).__name__
        print('ONE-CLICK STOPPED: ' + safe + '\nNo completion claimed. Earlier steps may already have changed or deleted data; inspect the recorded phase before retrying.', file=sys.stderr)
        return 1

if __name__ == '__main__':
    raise SystemExit(main())
