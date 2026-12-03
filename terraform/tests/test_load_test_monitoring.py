"""Offline render/ownership contracts; never connects to Kubernetes or AWS."""
import argparse
import base64
import importlib.util
from pathlib import Path
import subprocess
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[3]


class MonitoringContracts(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        chart = Path(ARGS.chart)
        assert yaml.safe_load((chart/'Chart.yaml').read_text(encoding='utf-8'))['version'] == '91.4.1'
        result = subprocess.run([ARGS.helm, 'template', 'lgtm-metrics', str(chart),
            '--namespace', 'monitoring', '--values', str(ROOT/'infra/monitoring/kube-prometheus-stack/values.yaml')],
            capture_output=True, text=True, encoding='utf-8')
        # Rendered Helm Secrets must never appear in logs or assertion output.
        if result.returncode: raise RuntimeError('Pinned monitoring chart rendering failed')
        cls.docs = [d for d in yaml.safe_load_all(result.stdout) if d]
        cls.prom = next(d for d in cls.docs if d['kind']=='Prometheus')

    def test_prometheus_storage_and_exact_cleanup_identity(self):
        spec = self.prom['spec']
        self.assertIn('storage', spec, 'Prometheus has no persistent storage')
        claim = spec['storage']['volumeClaimTemplate']['spec']
        self.assertEqual(claim['resources']['requests']['storage'], '10Gi')
        self.assertEqual(claim['accessModes'], ['ReadWriteOnce'])
        sc = yaml.safe_load((ROOT/'infra/monitoring/kube-prometheus-stack/storage-class.yaml').read_text(encoding='utf-8'))
        self.assertEqual(claim['storageClassName'], sc['metadata']['name'])
        self.assertEqual(sc['provisioner'], 'ebs.csi.aws.com')
        self.assertEqual(sc['parameters'], {'type':'gp3', 'encrypted':'true'})
        self.assertEqual(sc['volumeBindingMode'], 'WaitForFirstConsumer')
        self.assertEqual(sc['reclaimPolicy'], 'Delete')
        self.assertEqual(spec['retention'], '5d')
        self.assertEqual(spec['retentionSize'], '8GB')
        # Prometheus Operator's default volume and StatefulSet names, replica 0.
        name = self.prom['metadata']['name']
        pvc = f'prometheus-{name}-db-prometheus-{name}-0'
        module_spec = importlib.util.spec_from_file_location('cleanup', ROOT/'infra/terraform/scripts/base_runtime_cleanup.py')
        cleanup = importlib.util.module_from_spec(module_spec)
        module_spec.loader.exec_module(cleanup)
        self.assertIn(('monitoring', pvc), cleanup.CLAIMS)
        self.assertEqual(spec.get('replicas', 1), 1)

    def test_k6_receiver_is_enabled_without_a_public_service_or_ingress(self):
        self.assertTrue(self.prom['spec'].get('enableRemoteWriteReceiver', False))
        self.assertFalse(any(d['kind']=='Ingress' for d in self.docs))
        services = [d for d in self.docs if d['kind']=='Service']
        self.assertTrue(services)
        self.assertTrue(all(d['spec'].get('type', 'ClusterIP')=='ClusterIP' for d in services))

    def test_grafana_uses_existing_cloudwatch_role(self):
        sa = next(d for d in self.docs if d['kind']=='ServiceAccount' and d['metadata']['name']=='lgtm-metrics-grafana')
        self.assertEqual(sa['metadata']['annotations']['eks.amazonaws.com/role-arn'],
            'arn:aws:iam::123456789012:role/worker-ants-dev-grafana-cloudwatch')

    def test_exporter_and_existing_podmonitor_are_discoverable(self):
        kafka = next(d for d in yaml.safe_load_all((ROOT/'infra/kafka/kafka-cluster.yaml').read_text(encoding='utf-8')) if d['kind']=='Kafka')
        exporter = kafka['spec'].get('kafkaExporter')
        self.assertIsNotNone(exporter, 'Consumer lag exporter is missing')
        self.assertEqual(exporter['groupRegex'], '.*')
        self.assertEqual(exporter['topicRegex'], '.*')
        monitor = yaml.safe_load((ROOT/'infra/kafka/kafka-podmonitor.yaml').read_text(encoding='utf-8'))
        for key, val in self.prom['spec']['podMonitorSelector']['matchLabels'].items():
            self.assertEqual(monitor['metadata']['labels'][key], val)
        self.assertEqual(monitor['spec']['selector']['matchLabels'], {'strimzi.io/cluster': kafka['metadata']['name']})
        self.assertIn(kafka['metadata']['namespace'], monitor['spec']['namespaceSelector']['matchNames'])
        # Strimzi 0.45.0 KafkaExporter uses MetricsModel.METRICS_PORT_NAME.
        self.assertEqual([p['port'] for p in monitor['spec']['podMetricsEndpoints']], ['tcp-prometheus'])

    def test_eks_metrics_scrapes_match_alert_jobs_and_verify_tls(self):
        # A missing/misnamed scrape leaves the existing Down alert firing forever.
        ref = self.prom['spec'].get('additionalScrapeConfigs')
        self.assertIsNotNone(ref, 'EKS control-plane metrics are not collected')
        secret = next(d for d in self.docs if d['kind']=='Secret' and d['metadata']['name']==ref['name'])
        jobs = yaml.safe_load(base64.b64decode(secret['data'][ref['key']]))
        all_rules = [r for d in self.docs if d['kind']=='PrometheusRule'
                     for g in d['spec']['groups'] for r in g['rules']]
        for component, resource, alert in [
            ('kube-scheduler', 'ksh', 'KubeScheduler'),
            ('kube-controller-manager', 'kcm', 'KubeControllerManager'),
        ]:
            matches = [job for job in jobs if job['job_name']==component]
            self.assertEqual(len(matches), 1, 'A unique job must match the existing alert selector')
            job = matches[0]
            self.assertEqual(job['metrics_path'], f'/apis/metrics.eks.amazonaws.com/v1/{resource}/container/metrics')
            self.assertEqual(job['static_configs'][0]['targets'], ['kubernetes.default.svc:443'])
            self.assertEqual(job['scheme'], 'https')
            self.assertEqual(job['tls_config']['ca_file'], '/var/run/secrets/kubernetes.io/serviceaccount/ca.crt')
            self.assertFalse(job['tls_config'].get('insecure_skip_verify', False))
            self.assertEqual(job['authorization']['credentials_file'], '/var/run/secrets/kubernetes.io/serviceaccount/token')
            for suffix, expression in [('Down', f'absent(up{{job="{component}"}})'),
                                       ('InstanceUnreachable', f'up{{job="{component}"}} == 0')]:
                rules = [r for r in all_rules if r.get('alert')==alert+suffix]
                self.assertEqual(len(rules), 1, 'Missing-target and failed-scrape alerts must remain enabled')
                self.assertEqual(rules[0]['expr'], expression)
                self.assertEqual(rules[0]['for'], '15m')
            # EKS control-plane Pods are not discoverable by these generic selectors.
            self.assertFalse(any(d['kind'] in ('Service', 'ServiceMonitor') and
                                 d['metadata']['name'].endswith('-'+component) for d in self.docs))

    def test_eks_metrics_rbac_is_bound_to_prometheus_and_read_only(self):
        sa = self.prom['spec']['serviceAccountName']
        bindings = [d for d in self.docs if d['kind']=='ClusterRoleBinding' and
                    any(s.get('kind')=='ServiceAccount' and s.get('name')==sa and
                        s.get('namespace')=='monitoring' for s in d.get('subjects', []))]
        roles = {d['metadata']['name']: d for d in self.docs if d['kind']=='ClusterRole'}
        permissions = [r for b in bindings for r in roles[b['roleRef']['name']]['rules']
                       if 'metrics.eks.amazonaws.com' in r.get('apiGroups', [])]
        self.assertTrue(permissions, 'Prometheus gets HTTP 403 without EKS metrics permissions')
        self.assertEqual({resource for r in permissions for resource in r['resources']}, {'ksh/metrics', 'kcm/metrics'})
        self.assertTrue(all(r['verbs']==['get'] for r in permissions))


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--chart', required=True)
    parser.add_argument('--helm', default='helm')
    ARGS, remaining = parser.parse_known_args()
    unittest.main(argv=[__file__, *remaining])
