"""Exercise real selection/order logic; replace only Kubernetes/AWS transport."""
import copy
import importlib.util
from pathlib import Path
import unittest
from unittest import mock

PATH = Path(__file__).resolve().parents[1]/'scripts/base_runtime_cleanup.py'
spec = importlib.util.spec_from_file_location('base_runtime_cleanup', PATH)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


def obj(kind, name, namespace='', **spec):
    versions={'Application':'argoproj.io/v1alpha1','Ingress':'networking.k8s.io/v1',
        'Kafka':'kafka.strimzi.io/v1beta2','NodePool':'karpenter.sh/v1','NodeClaim':'karpenter.sh/v1'}
    return {'apiVersion':versions.get(kind,'v1'),'kind':kind, 'metadata':{'name':name, 'namespace':namespace,
        'uid':'uid-'+name, 'resourceVersion':'4'}, 'spec':spec}


def fixture():
    instance = {'InstanceId':'i-0123456789abcdef0','VpcId':'vpc-01234567',
        'State':{'Name':'running'}, 'RootDeviceName':'/dev/xvda',
        'Tags':[{'Key':'karpenter.sh/nodepool','Value':'default'},
            {'Key':'kubernetes.io/cluster/worker-ants-dev','Value':'owned'}],
        'BlockDeviceMappings':[{'DeviceName':'/dev/xvda','Ebs':{
            'VolumeId':'vol-0123456789abcdef1','DeleteOnTermination':True}}]}
    vol = {'VolumeId':'vol-0123456789abcdef0','State':'in-use',
        'AvailabilityZone':'ap-northeast-2a', 'Size':10,
        'CreateTime':'2026-10-22T00:00:00Z',
        'Tags':[{'Key':k,'Value':v} for k,v in {
            'KubernetesCluster':'worker-ants-dev',
            'ebs.csi.aws.com/cluster-name':'worker-ants-dev',
            'kubernetes.io/cluster/worker-ants-dev':'owned',
            'kubernetes.io/created-for/pvc/namespace':'kafka',
            'kubernetes.io/created-for/pvc/name':'data-my-kafka-cluster-dual-role-0',
            'kubernetes.io/created-for/pv/name':'pvc-12345678-1234-1234-1234-123456789012',
            'CSIVolumeName':'pvc-12345678-1234-1234-1234-123456789012'}.items()],
        'Attachments':[{'InstanceId':instance['InstanceId']}]}
    app = obj('Application','ant-backend-app','argocd',source={
        'repoURL':'https://github.com/worker-ants-ktcloud/3rd_project.git',
        'path':'charts/backend'}, destination={'namespace':'backend','server':'https://kubernetes.default.svc'},
        syncPolicy={'automated':{'selfHeal':True}})
    claim = obj('PersistentVolumeClaim','data-my-kafka-cluster-dual-role-0','kafka',
        volumeName='pvc-12345678-1234-1234-1234-123456789012')
    pv = obj('PersistentVolume','pvc-12345678-1234-1234-1234-123456789012',
        csi={'driver':'ebs.csi.aws.com','volumeHandle':vol['VolumeId']},
        claimRef={'namespace':'kafka','name':claim['metadata']['name'],
            'uid':claim['metadata']['uid']}, persistentVolumeReclaimPolicy='Retain')
    nodeclass={'group':'karpenter.k8s.aws','kind':'EC2NodeClass','name':'default'}
    nc = obj('NodeClaim','default-abc',nodeClassRef=nodeclass)
    nc['metadata']['labels']={'karpenter.sh/nodepool':'default'}
    nc['status']={'providerID':'aws:///ap-northeast-2a/'+instance['InstanceId']}
    ingress = obj('Ingress','backend','backend',ingressClassName='alb')
    ingress['metadata']['annotations']={'alb.ingress.kubernetes.io/group.name':'worker-ants-shared-alb'}
    arn='arn:aws:elasticloadbalancing:ap-northeast-2:123456789012:loadbalancer/app/test/0123'
    context={'account':'123456789012','cluster':'worker-ants-dev','vpc':'vpc-01234567',
        'owned_instances':[], 'owned_groups':['sg-01234567'],
        'databases':[], 'instances':[instance], 'volumes':[vol],
        'load_balancers':[{'LoadBalancerArn':arn,'VpcId':'vpc-01234567',
            'Tags':[{'Key':'elbv2.k8s.aws/cluster','Value':'worker-ants-dev'},
                {'Key':'ingress.k8s.aws/stack','Value':'worker-ants-shared-alb'}]}],
        'security_groups':[]}
    objects={'applications.argoproj.io':[app], 'ingresses':[ingress], 'services':[],
        'kafkas.kafka.strimzi.io':[obj('Kafka','my-kafka-cluster','kafka')],
        'pvc':[claim], 'pv':[pv], 'nodepools.karpenter.sh':[obj('NodePool','default',template={'spec':{'nodeClassRef':nodeclass}})],
        'nodeclaims.karpenter.sh':[nc], 'pods':[]}
    return context, objects


class Kube:
    def __init__(self, objects):
        self.objects=copy.deepcopy(objects)
        self.calls=[]
    def items(self, kind):
        return copy.deepcopy(self.objects.get(kind,[]))
    def delete(self, kind, item):
        self.calls.append(('delete',kind,item['name']))
        self.objects[kind]=[x for x in self.objects.get(kind,[])
            if x['metadata']['uid']!=item['uid']]
    def patch_app(self,item):
        self.calls.append(('cascade',item['name']))
    def wait_unused(self, claims):
        self.calls.append(('wait_unused',))


class CleanupTests(unittest.TestCase):
    def setUp(self):
        self.context, self.objects=fixture()
        self.kube=Kube(self.objects)

    def test_auth_and_alloy_apps_are_selected_with_verified_sources(self):
        auth=obj('Application','ant-auth-app','argocd',source={
            'repoURL':module.REPOSITORY+'.git','path':'charts/auth'},
            destination={'namespace':'shop','server':'https://kubernetes.default.svc'})
        alloy=obj('Application','lgtm-alloy-app','argocd',sources=[
            {'repoURL':'https://grafana.github.io/helm-charts','chart':'alloy'},
            {'repoURL':module.REPOSITORY+'.git','ref':'values'}],
            destination={'namespace':'monitoring','server':'https://kubernetes.default.svc'})
        self.kube.objects['applications.argoproj.io'] += [auth,alloy]
        plan=module.prepare(self.kube,self.context)
        self.assertEqual({x['name'] for x in plan['objects']['applications.argoproj.io']},
            {'ant-backend-app','ant-auth-app','lgtm-alloy-app'})
        self.assertEqual(self.kube.calls,[])
        for app,field,value in [(auth,'path','charts/unapproved'),(alloy,'chart','loki')]:
            changed=copy.deepcopy(app)
            (changed['spec'].get('source') or changed['spec']['sources'][0])[field]=value
            self.kube.objects['applications.argoproj.io']=[changed]
            with self.assertRaisesRegex(ValueError,'source'):
                module.prepare(self.kube,self.context)

    def test_live_db_preview_lists_prerequisites_but_apply_still_blocks(self):
        self.context['databases']=[{'DBInstanceIdentifier':'worker-ants-dev-postgresql',
            'DBSubnetGroup':{'VpcId':self.context['vpc']},
            'VpcSecurityGroups':[{'VpcSecurityGroupId':'sg-db'}]}]
        self.context['security_groups']=[{'GroupId':'sg-db','GroupName':'worker-ants-dev-postgresql',
            'OwnerId':module.ACCOUNT,'VpcId':self.context['vpc']}]
        plan=module.prepare(self.kube,self.context,preview=True)
        self.assertTrue(plan['prerequisites'])
        self.assertEqual(plan['groups'],[])
        self.assertEqual(self.kube.calls,[])
        with self.assertRaisesRegex(ValueError,'DB'):
            module.apply(self.kube,self.context,plan)
        self.assertEqual(self.kube.calls,[])
        self.context['databases']=[]
        self.context['security_groups']=[]
        with self.assertRaisesRegex(ValueError,'changed'):
            module.apply(self.kube,self.context,plan)
        self.assertEqual(self.kube.calls,[])

    def test_db_preview_does_not_allow_unproven_storage_or_security_groups(self):
        self.context['databases']=[{'DBInstanceIdentifier':'db',
            'DBSubnetGroup':{'VpcId':self.context['vpc']}}]
        self.context['security_groups']=[{'GroupId':'sg-foreign','GroupName':'worker-ants-dev-postgresql',
            'OwnerId':module.ACCOUNT,'VpcId':self.context['vpc']}]
        with self.assertRaisesRegex(ValueError,'security group'):
            module.prepare(self.kube,self.context,preview=True)
        self.assertEqual(self.kube.calls,[])

    def prometheus_fixture(self, suffix=''):
        name='prometheus-lgtm-metrics-kube-promethe-prometheus-db-prometheus-lgtm-metrics-kube-promethe-prometheus-0'+suffix
        claim=self.kube.objects['pvc'][0]
        claim['metadata'].update(name=name,namespace='monitoring',uid='uid-'+name)
        self.kube.objects['pv'][0]['spec']['claimRef'].update(
            name=name,namespace='monitoring',uid=claim['metadata']['uid'])
        for tag in self.context['volumes'][0]['Tags']:
            if tag['Key']=='kubernetes.io/created-for/pvc/namespace':tag['Value']='monitoring'
            if tag['Key']=='kubernetes.io/created-for/pvc/name':tag['Value']=name
        return name

    def test_prometheus_pvc_is_removed_only_with_matching_pv_and_aws_tags(self):
        name=self.prometheus_fixture()
        plan=module.prepare(self.kube,self.context)
        self.assertEqual(self.kube.calls,[])
        self.assertEqual([v['id'] for v in plan['volumes']],['vol-0123456789abcdef0'])
        module.apply(self.kube,self.context,plan)
        self.assertIn(('delete','pvc',name),self.kube.calls)

    def test_similar_prometheus_claim_is_never_automatically_deleted(self):
        self.prometheus_fixture('-another-team')
        with self.assertRaisesRegex(ValueError,'Unknown PVC'):
            module.prepare(self.kube,self.context)
        self.assertEqual(self.kube.calls,[])

    def test_prometheus_volume_with_foreign_tags_is_not_deleted(self):
        self.prometheus_fixture()
        self.context['volumes'][0]['Tags']=[x for x in self.context['volumes'][0]['Tags'] if x['Key']!='KubernetesCluster']
        with self.assertRaises(ValueError):module.prepare(self.kube,self.context)
        self.assertEqual(self.kube.calls,[])

    def test_external_dns_preview_is_read_only_and_uses_exact_release(self):
        helm=module.Helm('/temporary/config')
        release={'name':'external-dns','namespace':'kube-system','chart':'external-dns',
            'repository':'https://kubernetes-sigs.github.io/external-dns',
            'version':'1.23.0','disable_webhooks':False}
        row={'name':'external-dns','namespace':'kube-system','chart':'external-dns-1.23.0',
            'revision':'3','status':'deployed'}
        result=mock.Mock(returncode=0,stdout=module.json.dumps([row]).encode())
        with mock.patch.object(module.subprocess,'run',return_value=result) as run:
            checked=helm.inspect(release)
        self.assertEqual(checked['revision'],'3')
        self.assertFalse(checked['absent'])
        args=run.call_args.args[0]
        self.assertEqual(args[:2],['helm','list'])
        self.assertIn('^external-dns$',args)
        self.assertNotIn('values',args)

    def test_helm_denied_or_chart_drift_is_not_absence(self):
        helm=module.Helm('/temporary/config')
        release={'name':'external-dns','namespace':'kube-system','chart':'external-dns',
            'repository':'https://kubernetes-sigs.github.io/external-dns',
            'version':'1.23.0','disable_webhooks':False}
        for response in [mock.Mock(returncode=1,stdout=b''),
            mock.Mock(returncode=0,stdout=b'[{"name":"external-dns","namespace":"kube-system","chart":"different-1.0","revision":"1","status":"deployed"}]')]:
            with mock.patch.object(module.subprocess,'run',return_value=response):
                with self.assertRaises(ValueError):helm.inspect(release)

    def test_helm_uninstall_waits_and_rechecks_revision_then_absence(self):
        helm=module.Helm('/temporary/config')
        reviewed={'name':'external-dns','namespace':'kube-system','chart':'external-dns',
            'repository':'https://kubernetes-sigs.github.io/external-dns',
            'version':'1.23.0','disable_webhooks':False,'revision':'2','status':'deployed','absent':False}
        with mock.patch.object(helm,'inspect',side_effect=[reviewed,dict(reviewed,absent=True)]), \
             mock.patch.object(module.subprocess,'run',return_value=mock.Mock(returncode=0)) as run:
            helm.uninstall(reviewed)
        args=run.call_args.args[0]
        self.assertEqual(args[:3],['helm','uninstall','external-dns'])
        self.assertIn('--wait',args)
        self.assertNotIn('--no-hooks',args) # Match Terraform's normal uninstall behavior.
        with mock.patch.object(helm,'inspect',return_value=dict(reviewed,revision='3')), \
             mock.patch.object(module.subprocess,'run') as run:
            with self.assertRaisesRegex(ValueError,'changed'):helm.uninstall(reviewed)
            run.assert_not_called()
    def test_preview_selects_proven_resources_without_any_mutation(self):
        plan=module.prepare(self.kube,self.context)
        self.assertEqual(self.kube.calls,[])
        self.assertEqual(len(plan['volumes']),1)
        self.assertEqual(plan['volumes'][0]['id'],'vol-0123456789abcdef0')
        self.assertEqual(plan['instances'],['i-0123456789abcdef0'])
    def test_cascade_and_storage_cleanup_precede_nodepool_deletion(self):
        plan=module.prepare(self.kube,self.context)
        module.apply(self.kube,self.context,plan)
        order=[x[1] for x in self.kube.calls if x[0]=='delete']
        self.assertLess(order.index('applications.argoproj.io'),order.index('pvc'))
        self.assertLess(order.index('pvc'),order.index('nodepools.karpenter.sh'))
        self.assertEqual(self.kube.calls[0],('cascade','ant-backend-app'))
        self.assertFalse(any('secret' in str(x).lower() for x in self.kube.calls))
    def test_live_db_blocks_before_any_mutation(self):
        self.context['databases']=[{'DBInstanceIdentifier':'db','DBSubnetGroup':{'VpcId':self.context['vpc']}}]
        with self.assertRaisesRegex(ValueError,'DB'):
            module.prepare(self.kube,self.context)
        self.assertEqual(self.kube.calls,[])
    def test_other_vpc_db_is_outside_scope(self):
        self.context['databases']=[{'DBInstanceIdentifier':'db','DBSubnetGroup':{'VpcId':'vpc-other'}}]
        self.assertTrue(module.prepare(self.kube,self.context)['volumes'])
    def test_unknown_instance_and_root_disk_are_never_selected_as_data(self):
        self.context['volumes'][0]['VolumeId']='vol-0123456789abcdef1'
        with self.assertRaises(ValueError):module.prepare(self.kube,self.context)
        self.context,self.objects=fixture()
        self.context['instances'][0]['Tags']=[]
        with self.assertRaisesRegex(ValueError,'instance'):module.prepare(self.kube,self.context)
    def test_incomplete_or_foreign_volume_tags_stop_cleanup(self):
        for key in ('KubernetesCluster','kubernetes.io/created-for/pvc/name'):
            context=copy.deepcopy(self.context)
            context['volumes'][0]['Tags']=[x for x in context['volumes'][0]['Tags'] if x['Key']!=key]
            with self.assertRaises(ValueError):module.prepare(self.kube,context)
    def test_unknown_pvc_or_aws_lb_is_not_deleted(self):
        self.kube.objects['pvc'].append(obj('PersistentVolumeClaim','someone-elses-data','kafka'))
        with self.assertRaises(ValueError):module.prepare(self.kube,self.context)
        self.kube=Kube(self.objects)
        self.context['load_balancers'][0]['Tags']=[]
        with self.assertRaisesRegex(ValueError,'load balancer'):module.prepare(self.kube,self.context)
    def test_replaced_object_stops_apply_before_writes(self):
        plan=module.prepare(self.kube,self.context)
        self.kube.objects['pvc'][0]['metadata']['uid']='replacement'
        with self.assertRaises(ValueError):module.apply(self.kube,self.context,plan)
        self.assertEqual(self.kube.calls,[])
    def test_added_node_or_claim_after_review_stops_before_writes(self):
        plan=module.prepare(self.kube,self.context)
        self.kube.objects['nodepools.karpenter.sh'].append(obj('NodePool','unexpected'))
        with self.assertRaises(ValueError):module.apply(self.kube,self.context,plan)
        self.assertEqual(self.kube.calls,[])
    def test_application_set_or_unknown_application_does_not_get_suspended(self):
        self.kube.objects['applications.argoproj.io'][0]['metadata']['ownerReferences']=[{'kind':'ApplicationSet','name':'parent'}]
        with self.assertRaises(ValueError):module.prepare(self.kube,self.context)
    def test_foreign_argo_destination_or_source_is_rejected_before_cascade(self):
        self.kube.objects['applications.argoproj.io'][0]['spec']['destination']['server']='https://another-cluster.invalid'
        with self.assertRaises(ValueError):module.prepare(self.kube,self.context)
        self.kube=Kube(self.objects)
        self.kube.objects['applications.argoproj.io'][0]['spec']['source']['repoURL']='https://another-repo.invalid/team'
        with self.assertRaises(ValueError):module.prepare(self.kube,self.context)
    def test_reviewed_retained_pv_is_normally_removed_before_compute(self):
        plan=module.prepare(self.kube,self.context)
        module.apply(self.kube,self.context,plan)
        order=[x[1] for x in self.kube.calls if x[0]=='delete']
        self.assertIn('pv',order)
        self.assertLess(order.index('pvc'),order.index('pv'))
        self.assertLess(order.index('pv'),order.index('nodepools.karpenter.sh'))
    def test_retry_accepts_released_pv_whose_backing_disk_is_already_gone(self):
        self.kube.objects['pvc']=[]
        self.kube.objects['pv'][0]['status']={'phase':'Released'}
        self.context['volumes']=[]
        plan=module.prepare(self.kube,self.context)
        module.apply(self.kube,self.context,plan)
        self.assertIn(('delete','pv','pvc-12345678-1234-1234-1234-123456789012'),self.kube.calls)
    def test_omitted_existing_disk_is_not_treated_as_an_already_deleted_disk(self):
        self.kube.objects['pvc']=[]
        self.kube.objects['pv'][0]['status']={'phase':'Released'}
        self.kube.objects['pv'][0]['spec']['persistentVolumeReclaimPolicy']='Delete'
        self.context['all_volume_ids']=['vol-0123456789abcdef0']
        self.context['volumes']=[]
        with self.assertRaises(ValueError):module.prepare(self.kube,self.context)
        self.assertEqual(self.kube.calls,[])
    def test_migrated_legacy_aws_ebs_pv_uses_the_same_verified_aws_volume(self):
        spec=self.kube.objects['pv'][0]['spec']
        del spec['csi']
        spec['awsElasticBlockStore']={'volumeID':'aws://ap-northeast-2a/vol-0123456789abcdef0'}
        plan=module.prepare(self.kube,self.context)
        self.assertEqual([v['id'] for v in plan['volumes']],['vol-0123456789abcdef0'])
    def test_transport_delete_carries_uid_and_revision_preconditions(self):
        original=self.objects['pvc'][0]
        client=module.Kube('unused')
        client.run=mock.Mock(side_effect=[original,None])
        client._request_delete=mock.Mock()
        client.delete('pvc',module.identity(original))
        path,body=client._request_delete.call_args.args
        self.assertEqual(path,'/api/v1/namespaces/kafka/persistentvolumeclaims/data-my-kafka-cluster-dual-role-0')
        self.assertEqual(body['preconditions'],{'uid':original['metadata']['uid'],'resourceVersion':'4'})
    def test_transport_rejects_spec_change_before_delete(self):
        original=self.objects['pvc'][0]; approved=module.identity(original)
        changed=copy.deepcopy(original);changed['spec']['volumeName']='a-replacement-volume'
        client=module.Kube('unused');client.run=mock.Mock(return_value=changed)
        client._request_delete=mock.Mock()
        with self.assertRaises(ValueError):client.delete('pvc',approved)
        client._request_delete.assert_not_called()
    def test_deletion_failure_prevents_following_storage_and_compute_changes(self):
        plan=module.prepare(self.kube,self.context)
        self.kube.delete=lambda *args: (_ for _ in ()).throw(RuntimeError('controller timeout'))
        with self.assertRaises(RuntimeError):module.apply(self.kube,self.context,plan)
        self.assertEqual(self.kube.calls,[('cascade','ant-backend-app')])

    def test_project_ai_application_namespace_is_supported(self):
        app=self.kube.objects['applications.argoproj.io'][0]
        app['metadata']['name']='ant-ai-worker-app'
        app['spec']['source']['path']='ai/k8s'
        app['spec']['destination']['namespace']='ai'
        plan=module.prepare(self.kube,self.context)
        self.assertEqual(plan['objects']['applications.argoproj.io'][0]['name'],'ant-ai-worker-app')
        self.assertEqual(self.kube.calls,[])

    def add_kafka_pool(self):
        pool=obj('KafkaNodePool','dual-role','kafka')
        pool['apiVersion']='kafka.strimzi.io/v1beta2'
        pool['metadata']['labels']={'strimzi.io/cluster':'my-kafka-cluster'}
        self.kube.objects['kafkanodepools.kafka.strimzi.io']=[pool]

    def test_kafka_pool_cascade_precedes_wait_for_claim_users(self):
        self.add_kafka_pool()
        plan=module.prepare(self.kube,self.context)
        module.apply(self.kube,self.context,plan)
        self.assertLess(self.kube.calls.index(('delete','kafkanodepools.kafka.strimzi.io','dual-role')),
                        self.kube.calls.index(('wait_unused',)))

    def test_foreign_kafka_pool_cannot_be_cascaded(self):
        self.add_kafka_pool()
        self.kube.objects['kafkanodepools.kafka.strimzi.io'][0]['metadata']['labels']['strimzi.io/cluster']='other-team'
        with self.assertRaisesRegex(ValueError,'Kafka'):module.prepare(self.kube,self.context)
        self.assertEqual(self.kube.calls,[])

    def add_node_class(self):
        node_class=obj('EC2NodeClass','default',role='worker-ants-dev-karpenter-node')
        node_class['apiVersion']='karpenter.k8s.aws/v1'
        self.kube.objects['ec2nodeclasses.karpenter.k8s.aws']=[node_class]
        ref={'group':'karpenter.k8s.aws','kind':'EC2NodeClass','name':'default'}
        self.kube.objects['nodepools.karpenter.sh'][0]['spec']={'template':{'spec':{'nodeClassRef':ref}}}
        self.kube.objects['nodeclaims.karpenter.sh'][0]['spec']['nodeClassRef']=ref

    def test_node_class_cleanup_waits_for_node_pools_and_claims(self):
        self.add_node_class()
        plan=module.prepare(self.kube,self.context)
        module.apply(self.kube,self.context,plan)
        order=[x[1] for x in self.kube.calls if x[0]=='delete']
        self.assertIn('ec2nodeclasses.karpenter.k8s.aws',order)
        self.assertLess(order.index('nodeclaims.karpenter.sh'),order.index('ec2nodeclasses.karpenter.k8s.aws'))

    def test_external_iam_role_in_node_class_blocks_before_writes(self):
        self.add_node_class()
        self.kube.objects['ec2nodeclasses.karpenter.k8s.aws'][0]['spec']['role']='other-project-role'
        with self.assertRaisesRegex(ValueError,'NodeClass'):module.prepare(self.kube,self.context)
        self.assertEqual(self.kube.calls,[])

    def test_transient_argo_refresh_annotation_does_not_change_identity(self):
        original=self.objects['applications.argoproj.io'][0]
        changed=copy.deepcopy(original)
        changed['metadata']['annotations']={'argocd.argoproj.io/refresh':'normal'}
        self.assertEqual(module.identity(original),module.identity(changed))

    def test_transport_retries_revision_conflict_with_fresh_revision(self):
        original=self.objects['pvc'][0]; fresh=copy.deepcopy(original)
        fresh['metadata']['resourceVersion']='5'
        client=module.Kube('unused');client.run=mock.Mock(side_effect=[original,fresh,None])
        client._request_delete=mock.Mock(side_effect=[module.ConflictError('conflict'),None])
        with mock.patch.object(module.time,'sleep'):client.delete('pvc',module.identity(original))
        self.assertEqual(client._request_delete.call_count,2)
        self.assertEqual(client._request_delete.call_args.args[1]['preconditions']['resourceVersion'],'5')

    def test_conflict_retry_does_not_delete_replacement_or_changed_volume(self):
        for change in ('uid','volume'):
            original=self.objects['pvc'][0]; replaced=copy.deepcopy(original)
            if change=='uid':replaced['metadata']['uid']='recreated'
            else:replaced['spec']['volumeName']='other-volume'
            client=module.Kube('unused');client.run=mock.Mock(side_effect=[original,replaced])
            client._request_delete=mock.Mock(side_effect=module.ConflictError('conflict'))
            with mock.patch.object(module.time,'sleep'),self.assertRaises(ValueError):client.delete('pvc',module.identity(original))
            self.assertEqual(client._request_delete.call_count,1)

    def test_accepted_delete_tolerates_controller_progress_without_second_delete(self):
        original=self.objects['applications.argoproj.io'][0]; deleting=copy.deepcopy(original)
        deleting['metadata']['annotations']={'argocd.argoproj.io/refresh':'hard'}
        client=module.Kube('unused');client.run=mock.Mock(side_effect=[original,deleting,None])
        client._request_delete=mock.Mock()
        with mock.patch.object(module.time,'sleep'):client.delete('applications.argoproj.io',module.identity(original))
        client._request_delete.assert_called_once()

    def test_conflict_retries_are_bounded(self):
        original=self.objects['pvc'][0]
        client=module.Kube('unused');client.run=mock.Mock(return_value=original)
        client._request_delete=mock.Mock(side_effect=module.ConflictError('conflict'))
        with mock.patch.object(module.time,'sleep'),self.assertRaises(ValueError):client.delete('pvc',module.identity(original))
        self.assertLessEqual(client._request_delete.call_count,5)

    def test_application_patch_retries_with_fresh_uid_and_revision_tests(self):
        original=self.objects['applications.argoproj.io'][0];fresh=copy.deepcopy(original)
        fresh['metadata']['resourceVersion']='5'
        updated=copy.deepcopy(fresh);updated['spec']['syncPolicy'].pop('automated')
        client=module.Kube('unused')
        client.run=mock.Mock(side_effect=[original,module.ConflictError('revision'),fresh,updated])
        with mock.patch.object(module.time,'sleep'):client.patch_app(module.identity(original))
        payload=module.json.loads(client.run.call_args.args[7])
        self.assertEqual(payload[0]['value'],original['metadata']['uid'])
        self.assertEqual(payload[1]['value'],'5')

    def test_json_patch_test_failure_requires_proven_revision_change(self):
        original=self.objects['applications.argoproj.io'][0];fresh=copy.deepcopy(original)
        fresh['metadata']['resourceVersion']='5'
        updated=copy.deepcopy(fresh);updated['spec']['syncPolicy'].pop('automated')
        client=module.Kube('unused')
        client.run=mock.Mock(side_effect=[original,ValueError('patch failed'),fresh,fresh,updated])
        with mock.patch.object(module.time,'sleep'):client.patch_app(module.identity(original))
        self.assertEqual(client.run.call_count,5)
        client.run=mock.Mock(side_effect=[original,ValueError('denied'),original])
        with self.assertRaisesRegex(ValueError,'denied'):client.patch_app(module.identity(original))
        self.assertEqual(client.run.call_count,3)


if __name__=='__main__':unittest.main()
