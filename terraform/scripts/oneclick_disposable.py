"""Future shutdowns discard DB/PVC data; deployment configuration is retained.

This module does nothing on import. Only destroy() may remove data. Existing
preservation checkpoints retain their legacy restore semantics until a new
explicit destroy captures a disposable configuration checkpoint.
"""
import uuid

from oneclick import ACCOUNT, REGION, CLUSTER, OneClick, cluster_identity, require

DISCARD_PHASES={'discard-prepared','quiesced','controllers-cleaned','discarding-storage',
                'storage-discarded','cleanup-complete','destroyed'}
RESTORE_PHASES={'restoring-base','base-restored','configuration-restored',
                'empty-storage-restored','database-restored','restored'}


class DisposableOneClick:
    def __init__(self,runtime,store):
        self.r,self.store=runtime,store

    def destroy(self,plan_only=False):
        r,s=self.r,self.store
        r.identity()
        cluster,db=r.cluster(),r.database()
        previous=s.latest()
        if plan_only:
            if cluster:r.check_volumes(r.inspect(cluster))
            r.images()
            r.terraform('preview-destroy',plan_only=True)
            return {'preview':True,'data_policy':'discard','creates_data_backup':False}
        journal=s.read_phase(previous['checkpoint_id']) if previous else None
        phase=(journal or {}).get('name')
        intent=s.intent()
        if intent:
            require(intent.get('data_policy')=='discard',
                    'A previous preservation operation is unfinished; inspect its intent before changing policy.')
        if previous and previous.get('data_policy')!='discard':
            require(phase in {'restored','destroyed'},
                    'A legacy preservation/restore operation is unfinished; keep its original desired configuration and finish or inspect it before changing policy.')
        reuse=bool(previous and previous.get('data_policy')=='discard' and
                   (phase in DISCARD_PHASES or phase is None) and
                   (phase!='destroyed' or cluster is None))
        if previous and previous.get('data_policy')=='discard' and phase in RESTORE_PHASES-{'restored'}:
            raise ValueError('Restoration is unfinished. Inspect its recorded destination before starting deletion.')
        if reuse:
            record=previous
            bundle=r.read_bundle(s.artifact(record['checkpoint_id'],'kubernetes.json'))
        else:
            require(cluster is not None,'No active EKS or matching disposable deletion checkpoint; no data was discarded.')
            if intent:
                record=intent
                bundle=r.read_bundle(s.artifact(intent['checkpoint_id'],'kubernetes.json'))
                require(record['source']['endpoint']==cluster['endpoint'] and
                        record['source']['db_resource_id']==(db and db['DbiResourceId']),
                        'The interrupted deletion belongs to different source resources.')
            else:
                bundle=r.inspect(cluster)
                r.check_volumes(bundle)
                images=r.images()
                handoffs=r.handoffs()
                record={'data_policy':'discard', 'source':{
                    'account':ACCOUNT,'region':REGION,'cluster':CLUSTER,
                    'cluster_created_at':str(cluster['createdAt']),'endpoint':cluster['endpoint'],
                    'vpc_id':cluster['resourcesVpcConfig']['vpcId'],'db_resource_id':db and db['DbiResourceId']},
                    'volumes':bundle['volumes'],'images':images,
                    'network_handoff':handoffs['network'],'eks_handoff':handoffs['eks']}
                r.remote('validate-empty-restore',cluster,bundle)
                intent=s.stage(uuid.uuid4().hex,record,{'kubernetes.json':r.write_bundle(bundle)})
            record=s.publish(uuid.uuid4().hex,dict(record,intent_id=intent['checkpoint_id']),
                             {'kubernetes.json':r.write_bundle(bundle)})
            phase='discard-prepared'
            s.phase(record['checkpoint_id'],phase)
        ident=record['checkpoint_id']
        if intent:
            require(record.get('intent_id')==intent['checkpoint_id'],'A different unfinished intent blocks deletion.')
            s.clear_intent(intent['checkpoint_id'])
        source=record['source']
        require(cluster is None or cluster_identity(cluster)=={
            'endpoint':source['endpoint'],'created_at':source['cluster_created_at'],'vpc_id':source['vpc_id']},
            'Deletion checkpoint belongs to a different EKS incarnation.')
        if phase not in {'cleanup-complete','destroyed'}:
            require(cluster is not None and (db and db['DbiResourceId'])==source['db_resource_id'],
                    'Source DB presence/identity changed before reviewed deletion.')
        elif db:
            require(db['DbiResourceId']==source['db_resource_id'],'Unexpected DB blocks deletion retry.')
        r.images(record['images'])
        if phase not in {'storage-discarded','cleanup-complete','destroyed'}:
            if phase!='discarding-storage':
                # Never recapture scaled-to-zero desired configuration on retry.
                r.remote('quiesce',cluster,bundle)
                r.remote('protect',cluster,bundle)
                s.phase(ident,'quiesced')
                r.remote('cleanup-loadbalancers',cluster,bundle)
                r.remote('cleanup-nodes',cluster,bundle)
                r.cleanup_aws(record)
                s.phase(ident,'discarding-storage')
            # Destructive intent is durable before any PVC deletion. The worker
            # permits missing captured PVCs/PVs when resuming a partial delete.
            r.remote('discard-storage',cluster,bundle)
            r.check_discarded_volumes(bundle,wait=True)
            s.phase(ident,'storage-discarded')
        r.verify_discard(record,bundle)
        s.phase(ident,'cleanup-complete')
        if r.network_exists(record) or r.cluster() is not None or r.database() is not None:
            r.terraform('destroy',checkpoint=ident,discard_data=True)
        require(r.cluster() is None and r.database() is None,'Infrastructure deletion is incomplete; completion was not recorded.')
        r.check_discarded_volumes(bundle)
        purged=r.purge_data(s)
        r.images(record['images'])
        s.phase(ident,'destroyed')
        return {'completed':True,'data_policy':'discard','checkpoint':ident,
                'discarded_volumes':len(bundle['volumes']),'backup_cleanup':purged,
                'images_preserved':True,'configuration_preserved':True}

    def deploy(self,plan_only=False):
        r,s=self.r,self.store
        r.identity()
        record=s.latest()
        # A normal deploy must never erase already deployed data or change the
        # meaning of older successful preservation records.
        if not record or record.get('data_policy')!='discard':
            return OneClick(r,s).deploy(plan_only=plan_only)
        journal=s.read_phase(record['checkpoint_id']) or {}
        require(journal.get('name') in RESTORE_PHASES|{'destroyed'},
                'Data deletion is unfinished. Rerun destroy-all before a fresh-data restore; existing data was not overwritten.')
        bundle=r.read_bundle(s.artifact(record['checkpoint_id'],'kubernetes.json'))
        progress=dict(journal.get('details') or {})
        done=list(progress.get('completed',[]))
        cluster,db=r.cluster(),r.database()
        if db:
            require(db['DbiResourceId']==progress.get('db_resource_id'),
                    'Existing DB is not a verified fresh destination; no data will be overwritten.')
        if cluster:
            require(cluster_identity(cluster)==progress.get('target_cluster'),
                    'An unrecorded EKS destination exists; inspect it before recovery.')
        r.check_discarded_volumes(bundle)
        r.images(record['images'])
        if plan_only:
            r.terraform('base',plan_only=True)
            return {'preview':True,'data_policy':'discard','empty_data':True}
        if journal.get('name')=='restored':
            require(cluster is not None and (db is not None or not record['source'].get('db_resource_id')),
                    'Verified restored resources disappeared; inspect before recreating them.')
            r.terraform('base')
            if db:r.start_db(db,cluster)
            r.finish(dict(record,volumes=[]))
            return {'completed':True,'already_restored':True,'data_policy':'discard'}
        def step(name):
            if name not in done:done.append(name)
            progress['completed']=list(done)
            s.phase(record['checkpoint_id'],name,progress)
        if 'base-restored' not in done:
            s.phase(record['checkpoint_id'],'restoring-base',progress)
            r.terraform('base')
            cluster=r.cluster()
            require(cluster is not None,'Base infrastructure did not finish.')
            progress['target_cluster']=cluster_identity(cluster)
            step('base-restored')
        cluster=r.cluster()
        require(cluster_identity(cluster)==progress['target_cluster'],'Restore destination changed.')
        if 'configuration-restored' not in done:
            r.remote('restore-config',cluster,bundle,network_replacements=r.replacements(record),
                     reset_database_secrets=r.database() is None,empty_storage=True)
            step('configuration-restored')
        if 'empty-storage-restored' not in done:
            r.remote('restore-empty-storage',cluster,bundle)
            step('empty-storage-restored')
        if 'database-restored' not in done:
            if record['source'].get('db_resource_id'):
                require(r.database() is None,'Unexpected DB appeared before fresh database creation.')
                r.terraform('db',require_new=True)
                db=r.database()
                require(db and db['DBInstanceStatus']=='available','Fresh DB creation/access setup did not finish.')
                progress['db_resource_id']=db['DbiResourceId']
            else:
                require(r.database() is None,'DB-free source gained an unexpected database.')
                progress['db_resource_id']=None
            step('database-restored')
        resumed=r.remote('resume',cluster,bundle,network_replacements=r.replacements(record),empty_storage=True)
        r.finish(dict(record,volumes=[]))
        step('restored')
        return {'completed':True,'data_policy':'discard','empty_data':True,
                'previously_unready_workloads':resumed.get('previously_unready',[])}
