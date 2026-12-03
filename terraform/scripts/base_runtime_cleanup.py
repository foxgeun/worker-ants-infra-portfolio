"""Scoped Kubernetes cleanup. AWS deletion stays on the operator's Windows PC.

No Secret values, SQL, force detach or finalizer removal. The
coordinator supplies a fresh AWS inventory and reviews the exact target set.
"""
import base64
import hashlib
import json
import os
import re
import subprocess
import tempfile
import time
import ssl
from urllib.error import HTTPError
from urllib.parse import quote
from urllib.request import Request, urlopen

ACCOUNT='123456789012'
CLUSTER='worker-ants-dev'
NAMESPACES={'backend','shop','ai','kafka','monitoring','kubecost','istio-system'}
APPLICATIONS={'ant-backend-app','ant-frontend-app','ant-ai-worker-app','ant-auth-app','lgtm-alloy-app',
    'lgtm-monitoring-stack','lgtm-custom-manifests','ant-kubecost',
    'lgtm-loki-app','lgtm-tempo-app','lgtm-promtail-app'}
CLAIMS={('kafka','data-my-kafka-cluster-dual-role-'+str(i)) for i in range(3)} | {
    ('monitoring','storage-loki-0'),('kubecost','ant-kubecost-prometheus-server'),
    # Exact replica-0 PVC from kube-prometheus-stack 91.4.1 / lgtm-metrics.
    ('monitoring','prometheus-lgtm-metrics-kube-promethe-prometheus-db-prometheus-lgtm-metrics-kube-promethe-prometheus-0'),
    ('kubecost','ant-kubecost-cost-analyzer')}
KINDS=('applications.argoproj.io','ingresses','services','kafkas.kafka.strimzi.io',
    'kafkanodepools.kafka.strimzi.io','pvc','pv','nodepools.karpenter.sh',
    'nodeclaims.karpenter.sh','ec2nodeclasses.karpenter.k8s.aws')
REPOSITORY='https://github.com/worker-ants-ktcloud/3rd_project'
SOURCES={
    'ant-auth-app':{(REPOSITORY,'charts/auth','')},
    'lgtm-alloy-app':{('https://grafana.github.io/helm-charts','','alloy'),(REPOSITORY,'','')},
    'ant-backend-app':{(REPOSITORY,'charts/backend','')},
    'ant-frontend-app':{(REPOSITORY,'frontend/k8s','')},
    'ant-ai-worker-app':{(REPOSITORY,'ai/k8s','')},
    'lgtm-custom-manifests':{(REPOSITORY,'infra/monitoring/kube-prometheus-stack','')},
    'ant-kubecost':{('https://kubecost.github.io/cost-analyzer','','cost-analyzer'),(REPOSITORY,'','')},
    'lgtm-monitoring-stack':{('https://prometheus-community.github.io/helm-charts','','kube-prometheus-stack'),(REPOSITORY,'','')},
    **{name:{('https://grafana.github.io/helm-charts','',chart)} for name,chart in
        [('lgtm-loki-app','loki'),('lgtm-tempo-app','tempo'),('lgtm-promtail-app','promtail')]}}


def require(ok,message):
    if not ok:raise ValueError(message)


class ConflictError(ValueError):
    """Only a revision conflict may be retried after rechecking UID/spec."""


def tags(item):
    values=item.get('Tags',[])
    require(isinstance(values,list),'Incomplete AWS tags')
    result={entry['Key']:entry['Value'] for entry in values}
    require(len(result)==len(values),'Duplicate AWS tags')
    return result


def identity(item):
    m=item['metadata']
    require(bool(m.get('uid')) and bool(m.get('name')),'Incomplete Kubernetes identity')
    value={'name':m['name'],'namespace':m.get('namespace',''),'uid':m['uid']}
    # Status/resourceVersion changes are normal while waiting for confirmation.
    annotations=dict(m.get('annotations',{}))
    if item.get('kind')=='Application':annotations.pop('argocd.argoproj.io/refresh',None)
    protected={'spec':item.get('spec',{}),'apiVersion':item.get('apiVersion'),
        'kind':item.get('kind'),'annotations':annotations,
        'labels':m.get('labels',{}),'owners':m.get('ownerReferences',[])}
    value['spec_sha256']=hashlib.sha256(json.dumps(protected,sort_keys=True,
        separators=(',',':')).encode()).hexdigest()
    return value


def prepare(kube, context, *, preview=False):
    require(context['account']==ACCOUNT and context['cluster']==CLUSTER
        and re.fullmatch(r'vpc-[a-f0-9]+',context['vpc']),'Wrong cleanup target')
    prerequisites=[]
    db_groups=set()
    for db in context['databases']:
        require(db.get('DBSubnetGroup',{}).get('VpcId'),'Incomplete DB VPC identity')
        if db['DBSubnetGroup']['VpcId']==context['vpc']:
            require(preview,'DB still uses the VPC; DB cleanup is manual')
            require(bool(db.get('DBInstanceIdentifier')),'Incomplete DB identity')
            prerequisites.append('DB still uses the VPC: '+db['DBInstanceIdentifier'])
            db_groups.update(g['VpcSecurityGroupId'] for g in db.get('VpcSecurityGroups',[]) if g and g.get('VpcSecurityGroupId'))
    data={kind:kube.items(kind) for kind in KINDS}
    selected={kind:[] for kind in KINDS}
    for app in data['applications.argoproj.io']:
        m=app['metadata']
        if m['name'] not in APPLICATIONS:
            require(app.get('spec',{}).get('destination',{}).get('namespace') not in NAMESPACES,
                'Unknown Application can recreate selected runtime resources')
            require(not any(r.get('kind')=='Application' and r.get('name') in APPLICATIONS
                for r in app.get('status',{}).get('resources',[])),
                'Parent Application can recreate selected applications')
            continue
        require(m.get('namespace')=='argocd' and not m.get('ownerReferences'),
            'Application has a recreating owner; stop that owner first')
        require(app.get('spec',{}).get('destination',{}).get('namespace') in NAMESPACES,
            'Application destination is outside cleanup scope')
        expected_namespace={'ant-auth-app':'shop','lgtm-alloy-app':'monitoring'}.get(m['name'])
        require(not expected_namespace or app['spec']['destination']['namespace']==expected_namespace,
            'Application destination differs from approved project namespace')
        destination=app['spec']['destination']
        require((destination.get('server') in {'https://kubernetes.default.svc',context.get('cluster_endpoint')} and
            bool(destination.get('server')) and not destination.get('name')) or
            (destination.get('name')=='in-cluster' and not destination.get('server')),
            'Application targets another or unresolved cluster')
        sources=app['spec'].get('sources') or [app['spec'].get('source',{})]
        actual={(s.get('repoURL','').rstrip('/').removesuffix('.git'),s.get('path',''),s.get('chart','')) for s in sources}
        require(len(actual)==len(sources) and actual==SOURCES[m['name']], 'Application source differs from approved project sources')
        selected['applications.argoproj.io'].append(identity(app))
    for kind in ('ingresses','services'):
        for item in data[kind]:
            if kind=='services' and item.get('spec',{}).get('type')!='LoadBalancer':continue
            require(item['metadata'].get('namespace') in NAMESPACES,'Unknown ingress/service namespace')
            selected[kind].append(identity(item))
    for item in data['kafkas.kafka.strimzi.io']:
        require((item['metadata'].get('namespace'),item['metadata']['name'])==('kafka','my-kafka-cluster'),
            'Unknown Kafka resource')
        selected['kafkas.kafka.strimzi.io'].append(identity(item))
    for item in data['kafkanodepools.kafka.strimzi.io']:
        m=item['metadata']
        require((m.get('namespace'),m['name'])==('kafka','dual-role') and
            m.get('labels',{}).get('strimzi.io/cluster')=='my-kafka-cluster' and
            not m.get('ownerReferences'),'Unknown KafkaNodePool owner')
        selected['kafkanodepools.kafka.strimzi.io'].append(identity(item))
    claims={}
    for item in data['pvc']:
        key=(item['metadata'].get('namespace'),item['metadata']['name'])
        require(key in CLAIMS,'Unknown PVC; no automatic data disposal')
        claims[key]=item
        selected['pvc'].append(identity(item))
    pvs={}
    for item in data['pv']:
        spec=item.get('spec',{}); ref=spec.get('claimRef',{})
        key=(ref.get('namespace'),ref.get('name'))
        csi=spec.get('csi'); legacy=spec.get('awsElasticBlockStore')
        require(key in CLAIMS and bool(csi)!=bool(legacy),'Unknown PV or storage driver')
        if csi:
            require(csi.get('driver')=='ebs.csi.aws.com','Unknown PV storage driver')
            vid=csi.get('volumeHandle','')
        else:
            volume=legacy.get('volumeID','')
            match=re.fullmatch(r'(?:aws:///?ap-northeast-2[a-z]/)?(vol-[a-f0-9]{8,17})',volume)
            require(match is not None,'Legacy PV is not a Seoul EBS volume')
            vid=match[1]
        require(re.fullmatch(r'vol-[a-f0-9]{8,17}',vid),'Invalid PV EBS identity')
        if key in claims:
            require(ref.get('uid')==claims[key]['metadata']['uid'] and
                claims[key]['spec'].get('volumeName')==item['metadata']['name'],'PVC/PV identity differs')
        require(vid not in pvs,'Duplicate PV backing volume')
        pvs[vid]=(item,key)
        selected['pv'].append(identity(item))
    for kind in ('nodepools.karpenter.sh','nodeclaims.karpenter.sh'):
        selected[kind]=[identity(item) for item in data[kind]]
    for item in data['ec2nodeclasses.karpenter.k8s.aws']:
        require(item['metadata']['name']=='default' and not item['metadata'].get('ownerReferences')
            and item.get('spec',{}).get('role')=='worker-ants-dev-karpenter-node'
            and not item.get('spec',{}).get('instanceProfile'),'Unknown EC2NodeClass or external IAM owner')
        selected['ec2nodeclasses.karpenter.k8s.aws'].append(identity(item))
    for item in data['nodepools.karpenter.sh']+data['nodeclaims.karpenter.sh']:
        spec=item.get('spec',{})
        ref=(spec.get('template',{}).get('spec',{}) if item['kind']=='NodePool' else spec).get('nodeClassRef',{})
        require(ref=={'group':'karpenter.k8s.aws','kind':'EC2NodeClass','name':'default'},
            'NodePool/NodeClaim uses an unreviewed EC2NodeClass')
    pools={x['name'] for x in selected['nodepools.karpenter.sh']}
    node_claims={}
    for item in data['nodeclaims.karpenter.sh']:
        pool=item['metadata'].get('labels',{}).get('karpenter.sh/nodepool')
        require(pool in pools,'NodeClaim has no reviewed NodePool')
        provider=item.get('status',{}).get('providerID','')
        if provider:
            require(re.fullmatch(r'aws:///ap-northeast-2[a-z]/i-[a-f0-9]{8,17}',provider),
                'Invalid NodeClaim provider identity')
            node_claims[provider.rsplit('/',1)[1]]=pool
    roots=set(); dynamic=[]; all_instances=set()
    for instance in context['instances']:
        if instance.get('State',{}).get('Name')=='terminated':continue
        iid=instance['InstanceId']; all_instances.add(iid)
        require(instance.get('VpcId')==context['vpc'],'Wrong instance VPC')
        root=[disk['Ebs'] for disk in instance.get('BlockDeviceMappings',[]) if
            disk.get('DeviceName')==instance.get('RootDeviceName') and disk.get('Ebs')]
        require(len(root)==1 and root[0].get('DeleteOnTermination') is True,
            'Unknown/retained instance root disk; inspect manually')
        roots.add(root[0]['VolumeId'])
        if iid in context['owned_instances']:continue
        t=tags(instance)
        require(iid in node_claims and t.get('karpenter.sh/nodepool')==node_claims[iid]
            and (t.get('kubernetes.io/cluster/'+CLUSTER)=='owned' or
                t.get('eks:eks-cluster-name')==CLUSTER),'Unproven external instance')
        dynamic.append(iid)
    volumes=[]
    for volume in context['volumes']:
        vid=volume['VolumeId']; t=tags(volume)
        attached=volume.get('Attachments')
        require(isinstance(attached,list),'Incomplete volume attachments')
        relevant=vid in pvs or any(a.get('InstanceId') in all_instances for a in attached)
        relevant=relevant or (t.get('KubernetesCluster')==CLUSTER and
            'kubernetes.io/created-for/pvc/name' in t)
        if not relevant:continue
        if vid in roots:
            require(vid not in pvs,'Root disk cannot be selected as PVC data')
            continue
        key=(t.get('kubernetes.io/created-for/pvc/namespace'),t.get('kubernetes.io/created-for/pvc/name'))
        pv=t.get('kubernetes.io/created-for/pv/name')
        require(key in CLAIMS and t.get('KubernetesCluster')==CLUSTER and
            t.get('ebs.csi.aws.com/cluster-name')==CLUSTER and
            t.get('kubernetes.io/cluster/'+CLUSTER)=='owned' and
            re.fullmatch(r'pvc-[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}',pv or '')
            and t.get('CSIVolumeName')==pv,'Unproven PVC volume tags')
        require(not any(k.startswith('kubernetes.io/cluster/') and k!='kubernetes.io/cluster/'+CLUSTER for k in t),
            'Volume has another cluster owner')
        require(re.fullmatch(r'vol-[a-f0-9]{8,17}',vid) and
            re.fullmatch(r'ap-northeast-2[a-z]',volume.get('AvailabilityZone','')) and
            volume.get('CreateTime') and volume.get('Size',0)>0,'Incomplete volume identity')
        require(all(a.get('InstanceId') in all_instances for a in attached),'Volume attached outside selected VPC')
        if vid in pvs:
            item,ref=pvs[vid]
            require(item['metadata']['name']==pv and ref==key,'AWS volume/PV identity differs')
        volumes.append({'id':vid,'namespace':key[0],'claim':key[1],'pv':pv,
            'created':str(volume['CreateTime']),'size':volume['Size'],'az':volume['AvailabilityZone']})
    missing=set(pvs)-{x['id'] for x in volumes}
    regional_ids=set(context.get('all_volume_ids',[v['VolumeId'] for v in context['volumes']]))
    require(all(vid not in regional_ids and pvs[vid][1] not in claims and
        (pvs[vid][0].get('status',{}).get('phase') in ('Released','Failed') or
         pvs[vid][0]['metadata'].get('deletionTimestamp')) for vid in missing),
        'Active PV volume is missing from AWS inventory')
    stacks={item['metadata'].get('annotations',{}).get('alb.ingress.kubernetes.io/group.name') or
        item['metadata']['namespace']+'/'+item['metadata']['name'] for item in data['ingresses']}
    service_stacks={item['namespace']+'/'+item['name'] for item in selected['services']}
    lbs=[]
    for lb in context['load_balancers']:
        if lb.get('VpcId')!=context['vpc']:continue
        t=tags(lb)
        require(t.get('elbv2.k8s.aws/cluster')==CLUSTER and
            (t.get('ingress.k8s.aws/stack') in stacks or t.get('service.k8s.aws/stack') in service_stacks),
            'Unproven load balancer owner')
        require(lb.get('LoadBalancerArn','').startswith('arn:aws:elasticloadbalancing:ap-northeast-2:'+ACCOUNT+':'),
            'Wrong load balancer account/region')
        lbs.append(lb['LoadBalancerArn'])
    groups=[]
    for group in context['security_groups']:
        if group.get('VpcId')!=context['vpc'] or group.get('GroupName')=='default' or group['GroupId'] in context['owned_groups']:continue
        if preview and group['GroupId'] in db_groups:
            require(group.get('OwnerId')==ACCOUNT,'Wrong DB security group account')
            prerequisites.append('DB security group must be removed by its owner: '+group['GroupId'])
            continue
        t=tags(group)
        require(group.get('OwnerId')==ACCOUNT and t.get('elbv2.k8s.aws/cluster')==CLUSTER and
            group.get('GroupName','').startswith('k8s-') and
            'postgres' not in group.get('GroupName','').lower(),'Unknown or DB security group; DB cleanup is manual')
        groups.append({'id':group['GroupId'],'name':group['GroupName']})
    plan={'version':1,'account':ACCOUNT,'cluster':CLUSTER,'vpc':context['vpc'],
        'objects':{kind:sorted(items,key=lambda x:(x['namespace'],x['name'])) for kind,items in selected.items()},
        'volumes':sorted(volumes,key=lambda x:x['id']),'instances':sorted(dynamic),
        'load_balancers':sorted(lbs),'groups':sorted(groups,key=lambda x:x['id'])}
    if prerequisites:plan['prerequisites']=sorted(prerequisites)
    if context.get('helm'):
        plan['helm']=[Helm(kube.path).inspect(release) for release in context['helm']]
    require(len(json.dumps(plan).encode())<20000,'Cleanup plan exceeds bounded output; inspect manually')
    return plan


def apply(kube,context,plan):
    require(prepare(kube,context)==plan,'Cleanup selection changed since review; rerun')
    for item in plan['objects']['applications.argoproj.io']:
        kube.patch_app(item)
    for kind in ('applications.argoproj.io','kafkas.kafka.strimzi.io',
                 'kafkanodepools.kafka.strimzi.io','ingresses','services'):
        for item in plan['objects'][kind]:kube.delete(kind,item)
    kube.wait_unused(plan['objects']['pvc'])
    for item in plan['objects']['pvc']:kube.delete('pvc',item)
    for item in plan['objects']['pv']:kube.delete('pv',item)
    for release in plan.get('helm',[]):Helm(kube.path).uninstall(release)
    # Keep Karpenter, CSI and LB controllers alive throughout normal cleanup.
    for kind in ('nodepools.karpenter.sh','nodeclaims.karpenter.sh'):
        for item in plan['objects'][kind]:kube.delete(kind,item)
    for item in plan['objects']['ec2nodeclasses.karpenter.k8s.aws']:
        kube.delete('ec2nodeclasses.karpenter.k8s.aws',item)


class Helm:
    """Only the state-reviewed ExternalDNS release, reachable from the bastion.

    Never return Helm values/manifests (they can contain the DNS API token).
    Hooks follow the existing provider's disable_webhooks setting.
    """
    def __init__(self,path):self.path=path
    def inspect(self,release):
        require(release.get('name')=='external-dns' and release.get('namespace')=='kube-system'
            and release.get('chart')=='external-dns' and
            release.get('repository')=='https://kubernetes-sigs.github.io/external-dns'
            and re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+',release.get('version',''))
            and isinstance(release.get('disable_webhooks'),bool),'Unreviewed Helm release')
        header={key:release[key] for key in ('name','namespace','chart','repository','version','disable_webhooks')}
        result=subprocess.run(['helm','list','--all','--namespace','kube-system',
            '--filter','^external-dns$','--max','2','--output','json','--kubeconfig',self.path],
            capture_output=True,timeout=60)
        require(result.returncode==0,'Helm inventory failed; check Helm on bastion and EKS access (not treated as absent)')
        rows=json.loads(result.stdout)
        require(isinstance(rows,list) and len(rows)<=1,'Ambiguous Helm inventory')
        if not rows:return dict(header,absent=True)
        row=rows[0]
        require(row.get('name')==header['name'] and row.get('namespace')==header['namespace']
            and row.get('chart')==header['chart']+'-'+header['version'] and
            row.get('status') in ('deployed','failed','uninstalling') and
            re.fullmatch(r'[1-9][0-9]*',str(row.get('revision',''))),'Helm identity/version/status changed')
        return dict(header,absent=False,revision=str(row['revision']),status=row['status'])
    def uninstall(self,reviewed):
        current=self.inspect(reviewed)
        require(current==reviewed,'Helm release changed since review; rerun')
        if current['absent']:return
        args=['helm','uninstall','external-dns','--namespace','kube-system','--wait',
            '--timeout','10m','--kubeconfig',self.path]
        if reviewed['disable_webhooks']:args.append('--no-hooks')
        result=subprocess.run(args,capture_output=True,timeout=650)
        require(result.returncode==0,'ExternalDNS uninstall incomplete; keep bastion and rerun after inspection')
        require(self.inspect(reviewed)['absent'],'ExternalDNS is still present; state must not be forgotten')


class Kube:
    def __init__(self,path):
        self.path=path
        self.command=['kubectl','--kubeconfig',path,'--request-timeout=35s']
    def run(self,*args,payload=None,timeout=650):
        result=subprocess.run(self.command+list(args),input=payload,capture_output=True,timeout=timeout)
        if result.returncode and b'(Conflict)' in result.stderr:
            raise ConflictError('Kubernetes revision conflict; recheck the reviewed object')
        require(result.returncode==0,'Kubernetes '+args[0]+' failed; no force cleanup was attempted')
        return json.loads(result.stdout) if result.stdout.strip() else None
    def items(self,kind):
        crd={'applications.argoproj.io':'applications.argoproj.io',
            'kafkas.kafka.strimzi.io':'kafkas.kafka.strimzi.io',
            'kafkanodepools.kafka.strimzi.io':'kafkanodepools.kafka.strimzi.io',
            'ec2nodeclasses.karpenter.k8s.aws':'ec2nodeclasses.karpenter.k8s.aws',
            'nodepools.karpenter.sh':'nodepools.karpenter.sh','nodeclaims.karpenter.sh':'nodeclaims.karpenter.sh'}.get(kind)
        if crd:
            found=self.run('get','crd',crd,'--ignore-not-found=true','-o','json')
            if found is None:return []
        value=self.run('get',kind,'-A','-o','json')
        require(isinstance(value,dict) and isinstance(value.get('items'),list),'Incomplete Kubernetes inventory')
        return value['items']
    def current(self,kind,item,check_spec=True):
        args=['get',kind,item['name'],'--ignore-not-found=true','-o','json']
        if item['namespace']:args+=['-n',item['namespace']]
        value=self.run(*args)
        if value:
            require(value['metadata']['uid']==item['uid'],'Object replaced during cleanup')
            if check_spec:require(identity(value)['spec_sha256']==item['spec_sha256'],'Object spec changed during cleanup')
        return value
    def patch_app(self,item):
        for attempt in range(5):
            try:return self._patch_app(item)
            except ConflictError:
                if attempt==4:raise
                time.sleep(0.5)
    def _patch_app(self,item):
        value=self.current('applications.argoproj.io',item)
        if value is None:return
        finalizers=value['metadata'].get('finalizers',[])
        cascade='resources-finalizer.argocd.argoproj.io'
        patch=[{'op':'test','path':'/metadata/uid','value':item['uid']},
            {'op':'test','path':'/metadata/resourceVersion','value':value['metadata']['resourceVersion']}]
        if value.get('spec',{}).get('syncPolicy',{}).get('automated') is not None:
            patch.append({'op':'remove','path':'/spec/syncPolicy/automated'})
        if not any(x in finalizers for x in (cascade,cascade+'/background')):
            require(not value['metadata'].get('deletionTimestamp'),'Application deleting without cascade protection')
            patch.append({'op':'add','path':'/metadata/finalizers','value':finalizers+[cascade]})
        try:
            updated=self.run('patch','application',item['name'],'-n','argocd','--type=json',
                '-p',json.dumps(patch),'-o','json')
        except ConflictError:raise
        except ValueError:
            # A JSON Patch test failure may be HTTP 422 rather than 409.
            # Retry only after proving the same UID/spec has a newer revision.
            fresh=self.current('applications.argoproj.io',item)
            if fresh is not None and fresh['metadata']['resourceVersion']!=value['metadata']['resourceVersion']:
                raise ConflictError('Application revision changed during conditional patch') from None
            raise
        item['spec_sha256']=identity(updated)['spec_sha256']
    def delete(self,kind,item):
        for attempt in range(5):
            value=self.current(kind,item)
            if value is None:return
            if value['metadata'].get('deletionTimestamp'):break
            try:
                self._delete_current(kind,item,value)
                break
            except ConflictError:
                if attempt==4:raise
                time.sleep(0.5)
        deadline=time.monotonic()+600
        # An accepted DELETE can cause controller-owned metadata to change.
        # Keep checking UID while waiting; never issue a second name-only delete.
        while self.current(kind,item,check_spec=False) is not None:
            require(time.monotonic()<deadline,'Normal resource deletion timed out; finalizers were not removed')
            time.sleep(3)
    def _delete_current(self,kind,item,value):
        resources={'applications.argoproj.io':('argoproj.io','applications'),
            'kafkas.kafka.strimzi.io':('kafka.strimzi.io','kafkas'),
            'kafkanodepools.kafka.strimzi.io':('kafka.strimzi.io','kafkanodepools'),
            'ec2nodeclasses.karpenter.k8s.aws':('karpenter.k8s.aws','ec2nodeclasses'),
            'ingresses':('networking.k8s.io','ingresses'),'services':('','services'),
            'pvc':('','persistentvolumeclaims'),'pv':('','persistentvolumes'),
            'nodepools.karpenter.sh':('karpenter.sh','nodepools'),
            'nodeclaims.karpenter.sh':('karpenter.sh','nodeclaims')}
        group,resource=resources[kind]; api=value['apiVersion'].split('/')
        version=api[-1]
        require(re.fullmatch(r'v[0-9]+(?:(?:alpha|beta)[0-9]+)?',version) and
            (api[0]==group if group else api==['v1']),'Unexpected resource API group')
        path=('/apis/'+group+'/'+version if group else '/api/v1')
        if item['namespace']:path+='/namespaces/'+quote(item['namespace'],safe='')
        path+='/'+resource+'/'+quote(item['name'],safe='')
        self._request_delete(path,{'apiVersion':'v1','kind':'DeleteOptions','propagationPolicy':'Foreground',
            'preconditions':{'uid':item['uid'],'resourceVersion':value['metadata']['resourceVersion']}})
    def _request_delete(self,path,body):
        # kubectl's name-only delete has no UID precondition. Use the same EKS
        # token/CA with DeleteOptions so replacement objects cannot be deleted.
        with open(self.path,encoding='utf-8') as stream:config=json.load(stream)
        cluster=config['clusters'][0]['cluster']
        token_process=subprocess.run(['aws','eks','get-token','--cluster-name',CLUSTER,
            '--region','ap-northeast-2','--output','json','--no-cli-pager'],capture_output=True,timeout=30)
        require(token_process.returncode==0,'EKS token refresh failed')
        token=json.loads(token_process.stdout)['status']['token']
        tls=ssl.create_default_context(cadata=base64.b64decode(cluster['certificate-authority-data']).decode('ascii'))
        request=Request(cluster['server'].rstrip('/')+path,data=json.dumps(body).encode(),
            headers={'Authorization':'Bearer '+token,'Content-Type':'application/json'},method='DELETE')
        try:
            with urlopen(request,context=tls,timeout=35) as response:response.read(65536)
        except HTTPError as error:
            if error.code==404:return
            if error.code==409:raise ConflictError('Conditional deletion revision conflict') from None
            raise ValueError('Conditional Kubernetes deletion failed (HTTP '+str(error.code)+'); rerun after checking access/identity') from None
    def wait_unused(self,claims):
        deadline=time.monotonic()+600
        keys={(x['namespace'],x['name']) for x in claims}
        while True:
            used=any((pod['metadata'].get('namespace'),v.get('persistentVolumeClaim',{}).get('claimName')) in keys
                for pod in self.items('pods') for v in pod.get('spec',{}).get('volumes',[]))
            if not used:return
            require(time.monotonic()<deadline,'Pods still use the selected PVC; no force detach')
            time.sleep(5)


def main(request):
    require(request['mode'] in ('preview','apply'),'Invalid cleanup mode')
    with tempfile.TemporaryDirectory(prefix='base-runtime-cleanup-') as directory:
        path=os.path.join(directory,'config')
        with open(path,'w',encoding='utf-8') as stream:json.dump(request['kubeconfig'],stream)
        os.chmod(path,0o600)
        kube=Kube(path)
        if request['mode']=='preview':return {'plan':prepare(kube,request['context'],preview=True)}
        apply(kube,request['context'],request['plan'])
        return {'status':'runtime_cleaned','helm_absent':[r['name'] for r in request['plan'].get('helm',[])]}


if __name__=='__main__':
    try:
        request=json.loads(base64.b64decode(REQUEST_BASE64))
        print(json.dumps(main(request),separators=(',',':')))
    except Exception as error:
        print(json.dumps({'status':'error','error':str(error) if isinstance(error,ValueError) else type(error).__name__}))
        raise SystemExit(1)
