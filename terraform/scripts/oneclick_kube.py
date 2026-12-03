#!/usr/bin/env python3
"""Private JSON-over-SSH Kubernetes lifecycle worker; Python standard library only.

Never run this through SSM command text or log stdout: inspect returns Secret
objects. The coordinator authenticates SSH and encrypts the returned bundle.
Kube owns only API transport; handle() accepts a stateful adapter for offline tests.
No cloud deletion, force deletion, finalizer editing, or data formatting occurs.
"""
from __future__ import annotations

import copy
import json
import re
import subprocess
import sys
import time
from urllib.parse import quote


class SafetyError(RuntimeError):
    """An error whose message contains no Kubernetes response or Secret values."""


RESERVED = {"kube-system", "kube-public", "kube-node-lease"}
SCALED = {"Deployment", "StatefulSet", "ReplicaSet", "ReplicationController"}
AUTOSCALERS = {"HorizontalPodAutoscaler", "ScaledObject", "ScaledJob"}
EPHEMERAL = {"Event", "Endpoints", "EndpointSlice", "ControllerRevision", "Lease",
             "ComponentStatus", "Binding", "VolumeAttachment", "CSIStorageCapacity",
             "CSINode", "PodMetrics", "NodeMetrics", "TargetGroupBinding"}
MANAGED = {"CertificateSigningRequest", "ClusterTrustBundle", "FlowSchema",
           "PriorityLevelConfiguration", "CSIDriver", "RuntimeClass", "IPAddress", "ServiceCIDR",
           "StorageVersion", "StorageVersionMigration", "SelfSubjectReview"}
RUNTIME = {"Pod", "Node", "NodeClaim", "ReplicaSet"}
PAUSE_LABEL = "oneclick.worker-ants.io/paused"
RESTORE_LABEL = "oneclick.worker-ants.io/restored-from"
DATABASE_SECRETS = {
    ("backend", "rds-postgresql-admin"), ("backend", "rds-postgresql-app"),
    ("backend", "rds-postgresql-app-next"), ("backend", "rds-postgresql-auth-admin"),
    ("shop", "rds-postgresql-auth"),
    ("ai", "airflow-db"), ("ai", "airflow-feedback-db"),
}
ADMISSION = {"MutatingWebhookConfiguration", "ValidatingWebhookConfiguration", "APIService"}
METRICS_GROUPS = {"metrics.k8s.io", "external.metrics.k8s.io", "custom.metrics.k8s.io"}
GENERATED_HOSTPATHS = {
    ("istio-system", "istio-cni-node"): {"/opt/cni/bin", "/etc/cni/net.d", "/var/run/ztunnel", "/var/run/istio-cni", "/var/run/netns"},
    ("istio-system", "ztunnel"): {"/var/run/ztunnel"},
    ("monitoring", "promtail"): {"/run/promtail"},
}
IDENTITY_FIELDS = {"uid", "resourceVersion", "generation", "creationTimestamp",
                   "deletionTimestamp", "deletionGracePeriodSeconds", "managedFields",
                   "selfLink", "ownerReferences", "finalizers"}


def identity(obj):
    meta = obj["metadata"]
    return "|".join((obj["apiVersion"], obj["kind"], meta.get("namespace", ""), meta["name"]))


def reference(obj):
    return {"apiVersion": obj["apiVersion"], "kind": obj["kind"], "metadata": {
        k: v for k, v in obj["metadata"].items() if k in {"name", "namespace", "uid"}}}


def controller(obj):
    meta = obj["metadata"]
    haystack = " ".join([meta["name"], *map(str, meta.get("labels", {}).values())]).lower()
    return any(x in haystack for x in ("aws-load-balancer-controller", "karpenter"))


def essential(obj):
    meta = obj["metadata"]
    network_agent = meta.get("namespace") == "istio-system" and (
        meta["name"] in {"istio-cni-node", "ztunnel", "istiod"} or
        meta.get("labels", {}).get("app") in {"istio-cni", "istio-cni-node", "ztunnel", "istiod"} or
        any(o.get("kind") in {"DaemonSet", "ReplicaSet"} and
            (o.get("name") in {"istio-cni-node", "ztunnel"} or o.get("name", "").startswith("istiod-"))
            for o in meta.get("ownerReferences", [])))
    return meta.get("namespace", "") in RESERVED or controller(obj) or network_agent


def reconciler(obj):
    meta = obj["metadata"]
    hint = " ".join([meta.get("namespace", ""), meta["name"],
                     *map(str, meta.get("labels", {}).values())]).lower()
    return any(x in hint for x in ("argocd", "flux", "operator", "keda")) or \
        meta.get("annotations", {}).get("oneclick.worker-ants.io/reconciler") == "true"


def gitops(obj):
    meta = obj["metadata"]
    hint = (meta.get("namespace", "") + " " + meta["name"]).lower()
    return "argocd" in hint or "flux" in hint


def selected(obj):
    kind, meta = obj["kind"], obj["metadata"]
    ns, name = meta.get("namespace", ""), meta["name"]
    if kind in EPHEMERAL | RUNTIME | MANAGED:
        return False
    if kind == "APIService":
        service = obj.get("spec", {}).get("service", {})
        return bool(service.get("namespace")) and service["namespace"] not in RESERVED
    if kind == "PriorityClass" and name.startswith("system-"):
        return False
    if kind == "Namespace":
        return name not in RESERVED
    if ns in RESERVED:
        return ns == "kube-system" and controller(obj)
    if kind in {"ClusterRole", "ClusterRoleBinding"}:
        return not (name.startswith(("system:", "eks:", "aws-node", "ebs-csi", "vpc-resource-controller")) or
                    meta.get("labels", {}).get("kubernetes.io/bootstrapping") == "rbac-defaults")
    if kind == "Service" and ns == "default" and name == "kubernetes":
        return False
    if kind == "ConfigMap" and name == "kube-root-ca.crt":
        return False
    if kind == "Secret" and obj.get("type") == "kubernetes.io/service-account-token":
        return False
    return True


def sanitize(obj):
    result = copy.deepcopy(obj)
    result.pop("status", None)
    for field in IDENTITY_FIELDS:
        result["metadata"].pop(field, None)
    annotations = result["metadata"].get("annotations", {})
    for field in list(annotations):
        if field == "kubectl.kubernetes.io/last-applied-configuration" or field.startswith((
                "pv.kubernetes.io/", "volume.kubernetes.io/", "volume.beta.kubernetes.io/",
                "deployment.kubernetes.io/")):
            annotations.pop(field)
    if result["kind"] == "Service":
        spec = result.get("spec", {})
        for field in ("clusterIPs", "ipFamilies", "healthCheckNodePort"):
            spec.pop(field, None)
        if spec.get("clusterIP") != "None":
            spec.pop("clusterIP", None)
        for port in spec.get("ports", []):
            port.pop("nodePort", None)
    if result["kind"] in {"Job", "CronJob"}:
        spec = result.get("spec", {})
        if result["kind"] == "CronJob":
            spec = spec.get("jobTemplate", {}).get("spec", {})
        if not spec.get("manualSelector"):
            spec.pop("selector", None)
            labels = spec.get("template", {}).get("metadata", {}).get("labels", {})
            for k in ("controller-uid", "job-name", "batch.kubernetes.io/controller-uid", "batch.kubernetes.io/job-name"):
                labels.pop(k, None)
    return result


class Kube:
    """kubectl transport. All request bodies use stdin, all output stays private."""
    def __init__(self, endpoint, timeout=600):
        self.endpoint = endpoint
        self.timeout = timeout
        self.catalog = {}
        config = self._run("config", "view", "--minify", "-o", "json")
        clusters = config.get("clusters", [])
        if len(clusters) != 1 or clusters[0].get("cluster", {}).get("server") != endpoint:
            raise SafetyError("Kubernetes context endpoint identity mismatch")
        if clusters[0].get("cluster", {}).get("insecure-skip-tls-verify"):
            raise SafetyError("Kubernetes TLS verification must be enabled")
        self._discover()

    def _run(self, *args, body=None, missing=False):
        try:
            result = subprocess.run(["kubectl", "--request-timeout=60s", *args],
                input=None if body is None else json.dumps(body), text=True,
                capture_output=True, timeout=90, check=False)
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise SafetyError("Kubernetes transport failed") from None
        if result.returncode:
            if missing and "(NotFound)" in result.stderr:
                return None
            # kubectl error text may contain request bodies, annotations, or Secrets.
            raise SafetyError("Kubernetes API request failed; inspect privately on bastion")
        if not result.stdout.strip():
            return {}
        try:
            return json.loads(result.stdout)
        except ValueError:
            raise SafetyError("Kubernetes API returned invalid JSON") from None

    def _discover(self):
        groups = self._run("get", "--raw", "/apis").get("groups", [])
        versions = [("v1", "/api/v1")]
        versions += [(g["preferredVersion"]["groupVersion"], "/apis/" + g["preferredVersion"]["groupVersion"])
                     for g in groups if "preferredVersion" in g and g.get("name") not in METRICS_GROUPS]
        for version, path in versions:
            for resource in self._run("get", "--raw", path).get("resources", []):
                if "/" not in resource["name"] and "list" in resource.get("verbs", []):
                    self.catalog[(version, resource["kind"])] = (path, resource["name"], resource.get("namespaced", False))

    def _entry(self, ref):
        lookup = (ref["apiVersion"], ref["kind"])
        if lookup not in self.catalog:
            self._discover()
        if lookup not in self.catalog:
            # Captures use preferred API versions. Missing APIs are never silently skipped.
            raise SafetyError("Required Kubernetes API is unavailable")
        return self.catalog[lookup]

    def _path(self, ref, item=True):
        path, plural, namespaced = self._entry(ref)
        ns = ref.get("metadata", {}).get("namespace")
        if namespaced and ns:
            path += "/namespaces/" + quote(ns, safe="")
        path += "/" + plural
        if item:
            path += "/" + quote(ref["metadata"]["name"], safe="")
        return path

    def inventory(self):
        objects = []
        seen = set()
        for (version, kind), (base, plural, _) in self.catalog.items():
            if kind in EPHEMERAL | MANAGED or (version.startswith("metrics.k8s.io/")):
                continue
            for item in self._list(base + "/" + plural):
                item.setdefault("apiVersion", version)
                item.setdefault("kind", kind)
                # API aliases can expose the same object more than once.
                uid = item["metadata"].get("uid")
                if uid not in seen:
                    seen.add(uid)
                    objects.append(item)
        return objects

    def _list(self, path):
        result, token, seen_tokens = [], "", set()
        while True:
            url = path + "?limit=500"
            if token:
                url += "&continue=" + quote(token, safe="")
            page = self._run("get", "--raw", url)
            result.extend(page.get("items", []))
            token = page.get("metadata", {}).get("continue", "")
            if not token:
                return result
            if token in seen_tokens:
                raise SafetyError("Kubernetes list pagination did not advance")
            seen_tokens.add(token)

    def get(self, ref):
        return self._run("get", "--raw", self._path(ref), missing=True)

    def list_kind(self, kind):
        matches = [(version, k) for version, k in self.catalog if k == kind]
        if not matches:
            return []
        version, _ = matches[0]
        ref = {"apiVersion": version, "kind": kind, "metadata": {}}
        result = self._list(self._path(ref, item=False))
        for item in result:
            item.setdefault("kind", kind)
            item.setdefault("apiVersion", version)
        return result

    def patch(self, ref, operations):
        _, plural, _ = self._entry(ref)
        group = ref["apiVersion"].split("/")[0] if "/" in ref["apiVersion"] else ""
        resource = plural + ("." + group if group else "")
        args = ["patch", resource, ref["metadata"]["name"], "--type=json", "--patch-file=/dev/stdin", "-o", "json"]
        if ref["metadata"].get("namespace"):
            args += ["--namespace", ref["metadata"]["namespace"]]
        return self._run(*args, body=operations)

    def delete(self, ref):
        uid = ref["metadata"].get("uid")
        if not uid:
            raise SafetyError("Deletion requires a captured UID")
        conditions = {"uid": uid}
        if ref["metadata"].get("resourceVersion"):
            conditions["resourceVersion"] = ref["metadata"]["resourceVersion"]
        return self._run("delete", "--raw", self._path(ref), "-f", "-", body={
            "apiVersion": "v1", "kind": "DeleteOptions", "preconditions": conditions,
            "propagationPolicy": "Foreground"}, missing=True)

    def create(self, manifest):
        return self._run("create", "-f", "-", "-o", "json", body=manifest)

    def wait(self, predicate, reason):
        deadline = time.monotonic() + self.timeout
        while True:
            if predicate():
                return
            if time.monotonic() >= deadline:
                raise SafetyError(reason)
            time.sleep(3)


def disk_identity(pv):
    spec = pv.get("spec", {})
    csi = spec.get("csi", {})
    if csi:
        if csi.get("driver") != "ebs.csi.aws.com":
            raise SafetyError("Unsupported persistent storage: only EBS is supported")
        handle = csi.get("volumeHandle", "")
    elif "awsElasticBlockStore" in spec:
        if spec["awsElasticBlockStore"].get("partition"):
            raise SafetyError("Partitioned in-tree EBS storage requires manual migration before preservation")
        handle = spec["awsElasticBlockStore"].get("volumeID", "")
    else:
        raise SafetyError("Unsupported persistent storage: only EBS is supported")
    match = re.fullmatch(r"(?:aws://(?:ap-northeast-2[a-d])?/)?(vol-[0-9a-f]{8,17})", handle)
    if not match:
        raise SafetyError("Invalid EBS volume identity")
    zones = set()
    terms = spec.get("nodeAffinity", {}).get("required", {}).get("nodeSelectorTerms", [])
    for term in terms:
        term_zones = set()
        for exp in term.get("matchExpressions", []):
            if exp.get("key") in {"topology.kubernetes.io/zone", "failure-domain.beta.kubernetes.io/zone", "topology.ebs.csi.aws.com/zone"} and exp.get("operator") == "In":
                term_zones.update(exp.get("values", []))
        if len(term_zones) != 1:
            raise SafetyError("EBS storage requires an exact original availability zone")
        zones.update(term_zones)
    if len(zones) != 1 or not re.fullmatch(r"ap-northeast-2[a-d]", next(iter(zones), "")):
        raise SafetyError("EBS storage requires an exact original availability zone")
    return match[1], next(iter(zones))


def inspect(kube, endpoint):
    items = kube.inventory()
    resources = [sanitize(x) for x in items if selected(x)]
    claims = {(x["metadata"].get("namespace"), x["metadata"]["name"]): x
              for x in items if x["kind"] == "PersistentVolumeClaim"}
    volumes, seen = [], set()
    for pv in (x for x in items if x["kind"] == "PersistentVolume"):
        volume_id, zone = disk_identity(pv)
        if volume_id in seen:
            raise SafetyError("Duplicate EBS volume binding")
        seen.add(volume_id)
        claim = pv.get("spec", {}).get("claimRef", {})
        pvc = claims.get((claim.get("namespace"), claim.get("name")))
        if not pvc or pvc.get("spec", {}).get("volumeName") != pv["metadata"]["name"] or \
                claim.get("uid") != pvc["metadata"].get("uid") or pvc.get("status", {}).get("phase") != "Bound":
            raise SafetyError("Unmanaged or inconsistent persistent storage binding")
        if not selected(pvc):
            raise SafetyError("Persistent storage outside the preserved project configuration")
        volumes.append({"pv": pv["metadata"]["name"], "pvc": pvc["metadata"]["namespace"] + "/" + pvc["metadata"]["name"],
                        "volume_id": volume_id, "zone": zone, "pv_uid": pv["metadata"]["uid"],
                        "pvc_uid": pvc["metadata"]["uid"], "pv_manifest": sanitize(pv), "pvc_manifest": sanitize(pvc)})
    pending = []
    bound = {x["pvc"] for x in volumes}
    storage_classes = {x["metadata"]["name"]: x for x in items if x["kind"] == "StorageClass"}
    for (ns, name), pvc in claims.items():
        if ns + "/" + name not in bound:
            if pvc.get("spec", {}).get("volumeName") or pvc.get("status", {}).get("phase") not in ("Pending", None):
                raise SafetyError("Unrecorded persistent storage claim")
            if not selected(pvc):
                raise SafetyError("Pending storage outside preserved project configuration")
            storage_class = storage_classes.get(pvc.get("spec", {}).get("storageClassName"))
            if storage_class and storage_class.get("provisioner") not in {"ebs.csi.aws.com", "kubernetes.io/aws-ebs"}:
                raise SafetyError("Unsupported pending storage class")
            pending.append({"manifest": sanitize(pvc), "uid": pvc["metadata"]["uid"]})
    ephemeral_paths = []
    by_uid = {x["metadata"].get("uid"): x for x in items}
    for item in items:
        if item["kind"] == "ReplicaSet" and not essential(item) and not any(o.get("kind") == "Deployment" for o in item["metadata"].get("ownerReferences", [])):
            raise SafetyError("Standalone ReplicaSet requires explicit lifecycle support")
        if item["kind"] in SCALED | {"DaemonSet", "Pod", "Job", "CronJob"} and item["metadata"].get("namespace") not in RESERVED:
            spec = item.get("spec", {})
            podspec = spec if item["kind"] == "Pod" else spec.get("template", {}).get("spec", {})
            if item["kind"] == "CronJob":
                podspec = spec.get("jobTemplate", {}).get("spec", {}).get("template", {}).get("spec", {})
            for volume in podspec.get("volumes", []):
                if "hostPath" in volume:
                    mounts = [m for c in podspec.get("containers", []) + podspec.get("initContainers", []) + podspec.get("ephemeralContainers", [])
                              for m in c.get("volumeMounts", []) if m.get("name") == volume["name"]]
                    if mounts and all(m.get("readOnly") is True for m in mounts):
                        continue
                    owner = item if item["kind"] == "DaemonSet" else next((by_uid.get(o.get("uid")) for o in item["metadata"].get("ownerReferences", [])
                        if o.get("kind") == "DaemonSet" and by_uid.get(o.get("uid"), {}).get("metadata", {}).get("name") == o.get("name")), None)
                    path = volume["hostPath"].get("path", "").rstrip("/")
                    if owner and path in GENERATED_HOSTPATHS.get((owner["metadata"].get("namespace"), owner["metadata"]["name"]), set()):
                        note = {"kind": "DaemonSet", "namespace": owner["metadata"]["namespace"], "name": owner["metadata"]["name"], "path": path}
                        if note not in ephemeral_paths:
                            ephemeral_paths.append(note)
                        continue
                if any(v in volume for v in ("hostPath", "nfs", "csi", "ephemeral", "iscsi", "rbd", "cephfs", "awsElasticBlockStore")):
                    raise SafetyError("Unsupported inline persistent storage in project workload")
    lbs = [{"kind": x["kind"], "namespace": x["metadata"].get("namespace", ""), "name": x["metadata"]["name"],
            "uid": x["metadata"]["uid"], "apiVersion": x["apiVersion"]}
           for x in items if x["kind"] == "Ingress" or (x["kind"] == "Service" and x.get("spec", {}).get("type") == "LoadBalancer")]
    nodeclaims = []
    for x in items:
        if x["kind"] == "NodeClaim":
            provider = x.get("status", {}).get("providerID", "")
            if not re.fullmatch(r"aws:///ap-northeast-2[a-d]/i-[0-9a-f]{8,17}", provider):
                raise SafetyError("NodeClaim has no complete captured EC2 provider identity")
            nodeclaims.append({"name": x["metadata"]["name"], "uid": x["metadata"]["uid"],
                               "provider_id": provider, "apiVersion": x["apiVersion"]})
    standalone = [sanitize(x) for x in items if x["kind"] == "Pod" and not essential(x) and
                  not x["metadata"].get("ownerReferences") and x.get("status", {}).get("phase") not in {"Succeeded", "Failed"}]
    custom_pods = []
    item_uids = {x["metadata"].get("uid") for x in items if selected(x)}
    for pod in (x for x in items if x["kind"] == "Pod" and not essential(x) and pod_active(x)):
        owners = pod["metadata"].get("ownerReferences", [])
        if owners and not any(o.get("kind") in {"ReplicaSet", "StatefulSet", "DaemonSet", "Job", "ReplicationController"} for o in owners):
            if not all(o.get("uid") in item_uids for o in owners):
                raise SafetyError("Custom-owned workload Pod has an uncaptured controller identity")
            custom_pods.append(reference(pod))
    watched_pods = {identity(x) for x in standalone + custom_pods}
    pod_health = [{"pod": reference(pod), "ready": pod_ready(pod),
                   "owners": [reference(by_uid[o["uid"]]) for o in pod["metadata"].get("ownerReferences", [])]}
                  for pod in items if pod["kind"] == "Pod" and identity(pod) in watched_pods]
    return {"version": 1, "endpoint": endpoint, "resources": resources, "volumes": volumes,
            "pending_claims": pending, "load_balancers": lbs, "nodeclaims": nodeclaims,
            "identities": {identity(x): reference(x) for x in items}, "standalone_pods": standalone,
            "custom_owned_pods": custom_pods,
            "pod_health": pod_health,
            "ephemeral_paths": ephemeral_paths,
            "workload_health": {identity(x): status_ready(x, x) for x in items
                                if not essential(x) and x["kind"] in (SCALED - {"ReplicaSet"}) | {"DaemonSet"}}}


def current(kube, ref, missing=False):
    live = kube.get(ref)
    if live is None:
        if missing:
            return None
        raise SafetyError("Captured Kubernetes object is missing")
    if live["metadata"].get("uid") != ref["metadata"].get("uid"):
        raise SafetyError("Kubernetes object UID identity mismatch")
    return live


def update(kube, ref, fields):
    live = current(kube, ref)
    ops = [{"op": "test", "path": "/metadata/uid", "value": ref["metadata"]["uid"]}]
    if live["metadata"].get("resourceVersion"):
        ops.append({"op": "test", "path": "/metadata/resourceVersion", "value": live["metadata"]["resourceVersion"]})
    ops += [{"op": "add", "path": path, "value": value} for path, value in fields.items()]
    return kube.patch(ref, ops)


def captured(bundle, manifest):
    try:
        return bundle["identities"][identity(manifest)]
    except KeyError:
        raise SafetyError("Checkpoint lacks captured object identity") from None


def pause_manifest(manifest):
    paused = copy.deepcopy(manifest)
    kind = paused["kind"]
    if kind not in SCALED | {"CronJob", "Job", "DaemonSet"}:
        return paused
    spec = paused.setdefault("spec", {})
    if kind in SCALED:
        spec["replicas"] = 0
        if kind == "StatefulSet":
            spec["persistentVolumeClaimRetentionPolicy"] = {"whenScaled": "Retain", "whenDeleted": "Retain"}
    elif kind in {"CronJob", "Job"}:
        spec["suspend"] = True
    elif kind == "DaemonSet":
        spec.setdefault("template", {}).setdefault("spec", {}).setdefault("nodeSelector", {})[PAUSE_LABEL] = "true"
    return paused


def pod_active(pod):
    return pod.get("status", {}).get("phase") not in {"Succeeded", "Failed"}


def quiescent(kube, bundle):
    watched = (SCALED - {"ReplicaSet"}) | {"DaemonSet", "CronJob", "Job"} | AUTOSCALERS
    for kind in watched:
        for live in kube.list_kind(kind):
            if not essential(live) and identity(live) not in bundle["identities"]:
                return False
    for pod in kube.list_kind("Pod"):
        if not essential(pod) and pod_active(pod):
            return False
    for manifest in bundle["resources"]:
        if essential(manifest):
            continue
        kind = manifest["kind"]
        if kind not in SCALED | {"DaemonSet", "CronJob", "Job"} | AUTOSCALERS:
            continue
        live = current(kube, captured(bundle, manifest), missing=kind in AUTOSCALERS)
        if live is None:
            continue
        spec = live.get("spec", {})
        if kind == "HorizontalPodAutoscaler" or (kind in SCALED and spec.get("replicas", 1) != 0):
            return False
        if kind in {"ScaledObject", "ScaledJob"}:
            annotation = "autoscaling.keda.sh/paused-replicas" if kind == "ScaledObject" else "autoscaling.keda.sh/paused"
            if live["metadata"].get("annotations", {}).get(annotation) != ("0" if kind == "ScaledObject" else "true"):
                return False
        if kind in {"CronJob", "Job"} and not spec.get("suspend"):
            return False
        if kind == "DaemonSet" and spec.get("template", {}).get("spec", {}).get("nodeSelector", {}).get(PAUSE_LABEL) != "true":
            return False
    return True


def quiesce(kube, bundle):
    workloads = [x for x in bundle["resources"] if not essential(x) and x["kind"] in SCALED | {"DaemonSet", "CronJob", "Job"}]
    autoscalers = [x for x in bundle["resources"] if not essential(x) and x["kind"] in AUTOSCALERS]
    # Check every original identity before the first write, then test again atomically.
    for item in workloads + autoscalers:
        current(kube, captured(bundle, item), missing=item["kind"] in AUTOSCALERS)
    # A StatefulSet can otherwise delete PVCs as soon as replicas are reduced.
    # Change retention separately and wait for Kubernetes to release GC ownership
    # before scaling anything down, including operator-managed StatefulSets.
    for item in workloads:
        if item["kind"] != "StatefulSet":
            continue
        ref = captured(bundle, item)
        update(kube, ref, {"/spec/persistentVolumeClaimRetentionPolicy": {"whenScaled": "Retain", "whenDeleted": "Retain"}})
    kube.wait(lambda: not any(o.get("kind") in {"StatefulSet", "Pod"}
        for pvc in kube.list_kind("PersistentVolumeClaim")
        for o in pvc["metadata"].get("ownerReferences", [])), "PVC garbage-collection ownership must clear before scaling StatefulSets")
    reconcilers = [x for x in workloads if reconciler(x)]
    for item in (x for x in reconcilers if gitops(x)):
        update(kube, captured(bundle, item), {"/spec": pause_manifest(current(kube, captured(bundle, item)))["spec"]})
    def reconcilers_stopped(group):
        for pod in kube.list_kind("Pod"):
            if not pod_active(pod):
                continue
            for ctrl in group:
                if pod["metadata"].get("namespace") != ctrl["metadata"].get("namespace"):
                    continue
                selector = ctrl.get("spec", {}).get("selector", {}).get("matchLabels", {})
                if (selector and all(pod["metadata"].get("labels", {}).get(k) == v for k, v in selector.items())) or pod["metadata"]["name"].startswith(ctrl["metadata"]["name"]):
                    return False
        return True
    kube.wait(lambda: reconcilers_stopped([x for x in reconcilers if gitops(x)]), "GitOps controllers did not quiesce")
    # Admission endpoints must not disappear while their registrations can reject
    # subsequent shutdown writes. Their exact definitions remain in the bundle.
    for original in deferred_admission(bundle):
        ref = captured(bundle, original)
        if current(kube, ref, missing=True):
            kube.delete(ref)
        kube.wait(lambda ref=ref: kube.get(ref) is None, "Admission registration cleanup did not complete")
    for item in (x for x in reconcilers if not gitops(x)):
        update(kube, captured(bundle, item), {"/spec": pause_manifest(current(kube, captured(bundle, item)))["spec"]})
    kube.wait(lambda: reconcilers_stopped(reconcilers), "GitOps/operator controllers did not quiesce")
    for item in autoscalers:
        ref = captured(bundle, item)
        live = current(kube, ref, missing=True)
        if item["kind"] == "HorizontalPodAutoscaler":
            if live:
                kube.delete(ref)
            kube.wait(lambda ref=ref: kube.get(ref) is None, "Autoscaler deletion did not complete")
        elif live:
            annotations = copy.deepcopy(live["metadata"].get("annotations", {}))
            annotation = "autoscaling.keda.sh/paused-replicas" if item["kind"] == "ScaledObject" else "autoscaling.keda.sh/paused"
            annotations[annotation] = "0" if item["kind"] == "ScaledObject" else "true"
            update(kube, ref, {"/metadata/annotations": annotations})
    for item in workloads:
        if item not in reconcilers:
            update(kube, captured(bundle, item), {"/spec": pause_manifest(current(kube, captured(bundle, item)))["spec"]})
    for item in bundle.get("standalone_pods", []):
        ref = captured(bundle, item)
        if current(kube, ref, missing=True):
            kube.delete(ref)
    for ref in bundle.get("custom_owned_pods", []):
        if current(kube, ref, missing=True):
            kube.delete(ref)
    kube.wait(lambda: quiescent(kube, bundle), "Project workloads did not quiesce")


def verify_storage(kube, bundle, retained=True):
    live_pvs = kube.list_kind("PersistentVolume")
    live_pvcs = kube.list_kind("PersistentVolumeClaim")
    expected_pvs = {x["pv"] for x in bundle["volumes"]}
    expected_pvcs = {x["pvc"] for x in bundle["volumes"]} | {
        x["manifest"]["metadata"]["namespace"] + "/" + x["manifest"]["metadata"]["name"] for x in bundle["pending_claims"]}
    if {x["metadata"]["name"] for x in live_pvs} != expected_pvs or {
            x["metadata"]["namespace"] + "/" + x["metadata"]["name"] for x in live_pvcs} != expected_pvcs:
        raise SafetyError("Persistent storage inventory changed after checkpoint capture")
    for entry in bundle["volumes"]:
        pv = current(kube, captured(bundle, entry["pv_manifest"]))
        pvc = current(kube, captured(bundle, entry["pvc_manifest"]))
        if disk_identity(pv) != (entry["volume_id"], entry["zone"]):
            raise SafetyError("EBS volume identity changed after capture")
        if pvc.get("spec", {}).get("volumeName") != entry["pv"] or pv.get("spec", {}).get("claimRef", {}).get("uid") != entry["pvc_uid"]:
            raise SafetyError("Persistent storage binding changed after capture")
        if retained and pv["spec"].get("persistentVolumeReclaimPolicy") != "Retain":
            raise SafetyError("Persistent volume is not protected by Retain")
    for entry in bundle["pending_claims"]:
        live = current(kube, captured(bundle, entry["manifest"]))
        if live.get("spec", {}).get("volumeName") or live.get("status", {}).get("phase") not in {None, "Pending"}:
            raise SafetyError("Previously pending claim acquired unrecorded storage")


def assert_quiescent(kube, bundle):
    if not quiescent(kube, bundle):
        raise SafetyError("Project workloads must be quiescent before preservation or cleanup")


def storage_checkpoint(bundle):
    """Validate the original storage evidence without altering its audit metadata."""
    try:
        if not isinstance(bundle["volumes"], list) or not isinstance(bundle["pending_claims"], list) or not isinstance(bundle["identities"], dict):
            raise SafetyError("Checkpoint storage identity is incomplete")
        pvs, claims, disks = {}, {}, set()
        for entry in bundle["volumes"]:
            pv, pvc = entry["pv_manifest"], entry["pvc_manifest"]
            pv_ref, pvc_ref = captured(bundle, pv), captured(bundle, pvc)
            ns, name = pvc["metadata"]["namespace"], pvc["metadata"]["name"]
            claim = pv["spec"]["claimRef"]
            if pv["kind"] != "PersistentVolume" or pvc["kind"] != "PersistentVolumeClaim" or not selected(pvc) or \
                    pv["metadata"]["name"] != entry["pv"] or entry["pvc"] != ns + "/" + name or \
                    not entry["pv_uid"] or not entry["pvc_uid"] or \
                    pv_ref["metadata"]["uid"] != entry["pv_uid"] or pvc_ref["metadata"]["uid"] != entry["pvc_uid"] or \
                    pvc["spec"].get("volumeName") != entry["pv"] or \
                    (claim.get("namespace"), claim.get("name"), claim.get("uid")) != (ns, name, entry["pvc_uid"]) or \
                    disk_identity(pv) != (entry["volume_id"], entry["zone"]):
                raise SafetyError("Checkpoint storage binding identity mismatch")
            if entry["pv"] in pvs or identity(pvc) in claims or entry["volume_id"] in disks:
                raise SafetyError("Checkpoint contains shared or duplicate storage identity")
            pvs[entry["pv"]] = entry
            claims[identity(pvc)] = (pvc, pvc_ref, entry)
            disks.add(entry["volume_id"])
        for entry in bundle["pending_claims"]:
            pvc = entry["manifest"]
            ref = captured(bundle, pvc)
            if pvc["kind"] != "PersistentVolumeClaim" or not selected(pvc) or not pvc["metadata"]["namespace"] or \
                    not entry["uid"] or ref["metadata"]["uid"] != entry["uid"] or pvc["spec"].get("volumeName") or identity(pvc) in claims:
                raise SafetyError("Checkpoint pending storage identity mismatch")
            claims[identity(pvc)] = (pvc, ref, None)
        # A truncated entry list must not turn captured storage into an empty plan.
        recorded = {identity(e["pv_manifest"]) for e in pvs.values()} | set(claims)
        evidence = {k for k, ref in bundle["identities"].items() if ref.get("kind") in {"PersistentVolume", "PersistentVolumeClaim"}}
        if recorded != evidence:
            raise SafetyError("Checkpoint storage identity inventory is incomplete")
        return pvs, claims
    except (KeyError, TypeError, AttributeError):
        raise SafetyError("Checkpoint storage identity is incomplete") from None


def remaining_storage(kube, bundle):
    """Accept absence on retry, but never accept replacement or newly bound storage."""
    pvs, claims = storage_checkpoint(bundle)
    live_pvs, live_claims = kube.list_kind("PersistentVolume"), kube.list_kind("PersistentVolumeClaim")
    if any(pv["metadata"]["name"] not in pvs for pv in live_pvs) or any(identity(pvc) not in claims for pvc in live_claims):
        raise SafetyError("Persistent storage inventory changed after checkpoint capture")
    for pv in live_pvs:
        entry = pvs[pv["metadata"]["name"]]
        meta, spec = pv["metadata"], pv.get("spec", {})
        expected = entry["pvc_manifest"]["metadata"]
        claim = spec.get("claimRef", {})
        if meta.get("uid") != entry["pv_uid"] or disk_identity(pv) != (entry["volume_id"], entry["zone"]):
            raise SafetyError("Persistent volume UID or EBS identity changed after capture")
        if (claim.get("namespace"), claim.get("name"), claim.get("uid")) != (expected["namespace"], expected["name"], entry["pvc_uid"]):
            raise SafetyError("Persistent storage binding changed after capture")
    for pvc in live_claims:
        _, ref, entry = claims[identity(pvc)]
        if pvc["metadata"].get("uid") != ref["metadata"]["uid"]:
            raise SafetyError("Persistent claim UID identity changed after capture")
        if entry and pvc.get("spec", {}).get("volumeName") != entry["pv"]:
            raise SafetyError("Persistent storage binding changed after capture")
        if not entry and (pvc.get("spec", {}).get("volumeName") or pvc.get("status", {}).get("phase") not in {None, "Pending"}):
            raise SafetyError("Previously pending claim acquired unrecorded storage")
    return live_pvs, live_claims


def discard_storage(kube, bundle):
    storage_checkpoint(bundle)
    assert_quiescent(kube, bundle)
    remaining_storage(kube, bundle)  # Validate all identities before the first write.
    for entry in bundle["volumes"]:
        assert_quiescent(kube, bundle)
        live_pvs, _ = remaining_storage(kube, bundle)
        pv = next((x for x in live_pvs if x["metadata"]["name"] == entry["pv"]), None)
        if pv and pv["spec"].get("persistentVolumeReclaimPolicy") != "Delete":
            # Test the validated spec as well as the UID/version: a concurrent
            # rebinding must never redirect the controller's destructive action.
            ops = [{"op": "test", "path": "/metadata/uid", "value": entry["pv_uid"]},
                   {"op": "test", "path": "/spec", "value": pv["spec"]}]
            if pv["metadata"].get("resourceVersion"):
                ops.append({"op": "test", "path": "/metadata/resourceVersion", "value": pv["metadata"]["resourceVersion"]})
            ops.append({"op": "add", "path": "/spec/persistentVolumeReclaimPolicy", "value": "Delete"})
            kube.patch(reference(pv), ops)
    _, claims = storage_checkpoint(bundle)
    for claim_id in claims:
        assert_quiescent(kube, bundle)
        _, live_claims = remaining_storage(kube, bundle)
        pvc = next((x for x in live_claims if identity(x) == claim_id), None)
        if pvc:
            kube.delete(pvc)  # Transport sends UID and resourceVersion preconditions.
    def finished():
        assert_quiescent(kube, bundle)
        pvs, pvcs = remaining_storage(kube, bundle)
        return not pvs and not pvcs
    kube.wait(finished, "Persistent storage discard did not complete through the Kubernetes controller")


def verify_discarded(kube, bundle):
    storage_checkpoint(bundle)
    assert_quiescent(kube, bundle)
    pvs, pvcs = remaining_storage(kube, bundle)
    if pvs or pvcs:
        raise SafetyError("Persistent storage discard is incomplete")


def lb_ref(entry):
    return {"apiVersion": entry["apiVersion"], "kind": entry["kind"], "metadata": {
        "namespace": entry["namespace"], "name": entry["name"], "uid": entry["uid"]}}


def node_ref(entry):
    return {"apiVersion": entry.get("apiVersion", "karpenter.sh/v1"), "kind": "NodeClaim",
            "metadata": {"name": entry["name"], "uid": entry["uid"]}}


def cleanup_loadbalancers(kube, bundle):
    expected = {(x["kind"], x["namespace"], x["name"]) for x in bundle["load_balancers"]}
    for item in kube.list_kind("Ingress") + kube.list_kind("Service"):
        if item["kind"] == "Service" and item.get("spec", {}).get("type") != "LoadBalancer":
            continue
        if (item["kind"], item["metadata"].get("namespace", ""), item["metadata"]["name"]) not in expected:
            raise SafetyError("Uncaptured load balancer blocks cleanup")
    for entry in bundle["load_balancers"]:
        current(kube, lb_ref(entry), missing=True)
    for entry in bundle["load_balancers"]:
        ref = lb_ref(entry)
        if current(kube, ref, missing=True):
            kube.delete(ref)
        kube.wait(lambda ref=ref: kube.get(ref) is None, "Load balancer controller cleanup did not finish")


def cleanup_nodes(kube, bundle):
    entries = {x["name"]: x for x in bundle["nodeclaims"]}
    for live in kube.list_kind("NodeClaim"):
        entry = entries.get(live["metadata"]["name"])
        if not entry or live["metadata"].get("uid") != entry["uid"] or live.get("status", {}).get("providerID") != entry["provider_id"]:
            raise SafetyError("NodeClaim provider identity mismatch or uncaptured NodeClaim")
    providers = {x["provider_id"] for x in bundle["nodeclaims"]}
    nodes = {x["metadata"]["name"]: x for x in kube.list_kind("Node")}
    for node in nodes.values():
        provider = node.get("spec", {}).get("providerID")
        if provider not in providers:
            continue
        entry = next(e for e in bundle["nodeclaims"] if e["provider_id"] == provider)
        if not any(o.get("kind") == "NodeClaim" and o.get("name") == entry["name"] and o.get("uid") == entry["uid"]
                   for o in node["metadata"].get("ownerReferences", [])):
            raise SafetyError("Captured node owner identity does not match its NodeClaim")
    # Removing Karpenter nodes must not evict the controller executing termination.
    # Fail closed: the operator can move these controllers to the managed node group.
    for pod in kube.list_kind("Pod"):
        if not pod_active(pod) or not controller(pod):
            continue
        node = nodes.get(pod.get("spec", {}).get("nodeName"))
        if not node or node.get("spec", {}).get("providerID") in providers or \
                not node["metadata"].get("labels", {}).get("eks.amazonaws.com/nodegroup"):
            raise SafetyError("ALB/Karpenter controller must run on a managed node group before NodeClaim cleanup")
    for entry in bundle["nodeclaims"]:
        ref = node_ref(entry)
        if current(kube, ref, missing=True):
            kube.delete(ref)
    kube.wait(lambda: all(kube.get(node_ref(e)) is None for e in bundle["nodeclaims"]), "Karpenter NodeClaim cleanup did not finish")
    kube.wait(lambda: not any(n.get("spec", {}).get("providerID") in providers for n in kube.list_kind("Node")), "Captured Karpenter nodes still exist")
    # Coordinator additionally waits for the exact captured EC2 IDs to terminate.


def ensure_namespace(kube, name):
    ref = {"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": name}}
    if kube.get(ref) is None:
        kube.create(ref)


def restore_storage(kube, bundle):
    if bundle["volumes"] or bundle["pending_claims"]:
        def csi_ready():
            driver = any(d["metadata"]["name"] == "ebs.csi.aws.com" for d in kube.list_kind("CSIDriver"))
            controllers = [d for d in kube.list_kind("Deployment") if d["metadata"].get("namespace") == "kube-system"
                           and d["metadata"]["name"] == "ebs-csi-controller"]
            return driver and bool(controllers) and all(status_ready(d, d) for d in controllers)
        kube.wait(csi_ready, "Managed EBS CSI driver/controller is not ready for preserved storage")
    for entry in bundle["volumes"]:
        pv, pvc = sanitize(entry["pv_manifest"]), sanitize(entry["pvc_manifest"])
        if disk_identity(pv) != (entry["volume_id"], entry["zone"]):
            raise SafetyError("Checkpoint EBS volume identity mismatch")
        ensure_namespace(kube, pvc["metadata"]["namespace"])
        old = pv["spec"].pop("awsElasticBlockStore", None)
        if old:
            pv["spec"]["csi"] = {"driver": "ebs.csi.aws.com", "volumeHandle": entry["volume_id"],
                                  "fsType": old.get("fsType", "ext4")}
            if old.get("readOnly"):
                pv["spec"]["csi"]["readOnly"] = True
            if old.get("partition"):
                raise SafetyError("Partitioned in-tree EBS storage requires manual migration")
        pv["spec"]["persistentVolumeReclaimPolicy"] = "Retain"
        pv["spec"]["claimRef"] = {"namespace": pvc["metadata"]["namespace"], "name": pvc["metadata"]["name"]}
        pvc["spec"]["volumeName"] = pv["metadata"]["name"]
        live_pv, live_pvc = kube.get(pv), kube.get(pvc)
        if live_pv:
            if disk_identity(live_pv) != (entry["volume_id"], entry["zone"]) or live_pv.get("spec", {}).get("persistentVolumeReclaimPolicy") != "Retain":
                raise SafetyError("Existing PV volume identity or retention mismatch; data will not be overwritten")
            claim = live_pv.get("spec", {}).get("claimRef", {})
            if claim.get("name") != pvc["metadata"]["name"] or claim.get("namespace") != pvc["metadata"]["namespace"] or \
                    (claim.get("uid") and (not live_pvc or claim["uid"] != live_pvc["metadata"].get("uid"))):
                raise SafetyError("Existing PV claim identity mismatch")
        if live_pvc and live_pvc.get("spec", {}).get("volumeName") != entry["pv"]:
            raise SafetyError("Existing PVC points at a different volume; data will not be overwritten")
        if not live_pv:
            kube.create(pv)
        if not live_pvc:
            kube.create(pvc)
        kube.wait(lambda pvc=pvc: (kube.get(pvc) or {}).get("status", {}).get("phase") == "Bound", "Preserved PVC did not bind to its original EBS volume")
    for entry in bundle["pending_claims"]:
        pvc = sanitize(entry["manifest"])
        ensure_namespace(kube, pvc["metadata"]["namespace"])
        live = kube.get(pvc)
        if live and live.get("spec", {}).get("volumeName"):
            raise SafetyError("Previously pending claim now has an unrecorded volume")
        if live is None:
            kube.create(pvc)


def empty_claims(bundle):
    _, claims = storage_checkpoint(bundle)
    result = []
    for original, _, _ in claims.values():
        pvc = sanitize(original)
        spec = pvc["spec"]
        if not isinstance(spec.get("storageClassName"), str) or not spec["storageClassName"]:
            raise SafetyError("Empty storage requires the original named dynamic StorageClass")
        # Whitelist provisioning inputs; never replay prebinding, selectors,
        # snapshot/clone sources, or implementation-specific old disk settings.
        pvc["spec"] = {k: v for k, v in spec.items() if k in {"storageClassName", "accessModes", "resources", "volumeMode"}}
        pvc["metadata"].setdefault("labels", {})[RESTORE_LABEL] = restoration_tag(bundle)
        result.append(pvc)
    return result


def assert_restore_quiescent(kube, bundle):
    guard = copy.deepcopy(bundle)
    for original in bundle["resources"]:
        if essential(original) or original["kind"] not in SCALED | {"DaemonSet", "CronJob", "Job"} | AUTOSCALERS:
            continue
        live = kube.get(original)
        if live is None and original["kind"] in AUTOSCALERS:
            continue
        restored_identity(live, original, bundle)
        guard["identities"][identity(original)] = reference(live)
    assert_quiescent(kube, guard)


def verify_empty_storage(kube, bundle, manifests):
    _, captured_claims = storage_checkpoint(bundle)
    desired = {identity(pvc): pvc for pvc in manifests}
    classes = {x["metadata"]["name"]: x for x in kube.list_kind("StorageClass")}
    for pvc in manifests:
        storage_class = classes.get(pvc["spec"]["storageClassName"])
        if not storage_class or storage_class.get("provisioner") not in {"ebs.csi.aws.com", "kubernetes.io/aws-ebs"}:
            raise SafetyError("Original dynamic EBS StorageClass is missing or unsupported")
    live_claims = {identity(x): x for x in kube.list_kind("PersistentVolumeClaim")}
    live_pvs = {x["metadata"]["name"]: x for x in kube.list_kind("PersistentVolume")}
    if set(live_claims) - set(desired):
        raise SafetyError("Unexpected persistent storage inventory blocks empty restore")
    old_pvs = {x["pv"] for x in bundle["volumes"]}
    old_disks = {x["volume_id"] for x in bundle["volumes"]}
    expected_pvs, fresh_disks = set(), set()
    for claim_id, pvc in live_claims.items():
        spec, wanted = pvc.get("spec", {}), desired[claim_id]["spec"]
        if pvc["metadata"].get("labels", {}).get(RESTORE_LABEL) != restoration_tag(bundle) or \
                pvc["metadata"].get("uid") == captured_claims[claim_id][1]["metadata"]["uid"]:
            raise SafetyError("Existing PVC identity belongs to a different or original recovery")
        if any(k in spec for k in ("dataSource", "dataSourceRef", "selector")):
            raise SafetyError("Empty restore retry PVC contains a snapshot, clone source, or binding selector")
        if any(spec.get(k, "Filesystem" if k == "volumeMode" else None) != wanted.get(k, "Filesystem" if k == "volumeMode" else None)
               for k in ("storageClassName", "accessModes", "resources", "volumeMode")):
            raise SafetyError("Existing PVC provisioning configuration differs from empty recovery")
        pv_name = spec.get("volumeName")
        if not pv_name:
            continue  # WaitForFirstConsumer claims intentionally remain Pending.
        if pv_name in old_pvs:
            raise SafetyError("Empty restore must not bind an original persistent volume")
        pv = live_pvs.get(pv_name)
        if not pv:
            raise SafetyError("Empty restore PVC binding has no matching persistent volume")
        volume_id, _ = disk_identity(pv)
        claim = pv.get("spec", {}).get("claimRef", {})
        if volume_id in old_disks:
            raise SafetyError("Empty restore must not reuse an original EBS volume identity")
        if volume_id in fresh_disks:
            raise SafetyError("Empty restore found a shared or duplicate EBS volume identity")
        fresh_disks.add(volume_id)
        if (claim.get("namespace"), claim.get("name"), claim.get("uid")) != \
                (pvc["metadata"]["namespace"], pvc["metadata"]["name"], pvc["metadata"].get("uid")) or \
                pv["spec"].get("storageClassName") != wanted["storageClassName"] or \
                pv["metadata"].get("annotations", {}).get("pv.kubernetes.io/provisioned-by") not in {"ebs.csi.aws.com", "kubernetes.io/aws-ebs"}:
            raise SafetyError("Empty restore persistent volume dynamic binding identity mismatch")
        expected_pvs.add(pv_name)
    if set(live_pvs) != expected_pvs:
        raise SafetyError("Unexpected persistent storage inventory blocks empty restore")


def restore_empty_storage(kube, bundle):
    manifests = empty_claims(bundle)
    assert_restore_quiescent(kube, bundle)
    verify_empty_storage(kube, bundle, manifests)
    if manifests:
        def csi_ready():
            driver = any(d["metadata"]["name"] == "ebs.csi.aws.com" for d in kube.list_kind("CSIDriver"))
            controllers = [d for d in kube.list_kind("Deployment") if d["metadata"].get("namespace") == "kube-system"
                           and d["metadata"]["name"] == "ebs-csi-controller"]
            return driver and bool(controllers) and all(status_ready(d, d) for d in controllers)
        kube.wait(csi_ready, "Managed EBS CSI driver/controller is not ready for empty storage")
    for pvc in manifests:
        assert_restore_quiescent(kube, bundle)
        verify_empty_storage(kube, bundle, manifests)
        ensure_namespace(kube, pvc["metadata"]["namespace"])
        if kube.get(pvc) is None:
            kube.create(pvc)
    verify_empty_storage(kube, bundle, manifests)


def remap(value, replacements):
    if isinstance(value, str):
        for before, after in replacements.items():
            value = value.replace(before, after)
        return value
    if isinstance(value, list):
        return [remap(x, replacements) for x in value]
    if isinstance(value, dict):
        return {k: remap(v, replacements) for k, v in value.items()}
    return value


def restoration_tag(bundle):
    import hashlib
    # Hash only non-secret identity; labels cannot hold full endpoint URLs.
    return hashlib.sha256(bundle["endpoint"].encode()).hexdigest()[:32]


def deferred_admission(bundle):
    return [x for x in bundle["resources"] if x["kind"] in ADMISSION and not controller(x)
            and not x["metadata"]["name"].startswith("aws-load-balancer")]


def admission_backends(bundle):
    """Resolve webhook Service selectors to workloads that must start first."""
    service_names = set()
    for item in deferred_admission(bundle):
        services = [item.get("spec", {}).get("service", {})] if item["kind"] == "APIService" else [w.get("clientConfig", {}).get("service", {}) for w in item.get("webhooks", [])]
        service_names.update((s.get("namespace"), s.get("name")) for s in services if s.get("name"))
    selectors = [(s["metadata"].get("namespace"), s.get("spec", {}).get("selector", {})) for s in bundle["resources"]
                 if s["kind"] == "Service" and (s["metadata"].get("namespace"), s["metadata"]["name"]) in service_names]
    return {identity(w) for w in bundle["resources"] if w["kind"] in SCALED | {"DaemonSet"}
            for namespace, selector in selectors if selector and namespace == w["metadata"].get("namespace") and
            all(w.get("spec", {}).get("template", {}).get("metadata", {}).get("labels", {}).get(k) == v for k, v in selector.items())}


def captured_operator_storage_class(original, storage, bundle):
    """Resolve a Strimzi default only from claims belonging to this exact pool."""
    meta = original["metadata"]
    if original["kind"] != "KafkaNodePool" or not original["apiVersion"].startswith("kafka.strimzi.io/") or not bundle:
        raise SafetyError("Empty operator storage requires captured StorageClass ownership evidence")
    cluster = meta.get("labels", {}).get("strimzi.io/cluster")
    if not cluster:
        raise SafetyError("Empty operator storage lacks captured StorageClass ownership evidence")
    prefix = "data-" + (str(storage["id"]) + "-" if "id" in storage else "") + cluster + "-" + meta["name"] + "-"
    _, claims = storage_checkpoint(bundle)
    classes = set()
    for pvc, _, entry in claims.values():
        claim_meta = pvc["metadata"]
        labels = claim_meta.get("labels", {})
        if claim_meta.get("namespace") != meta.get("namespace") or not re.fullmatch(re.escape(prefix) + r"[0-9]+", claim_meta["name"]) or \
                labels.get("strimzi.io/cluster") != cluster or labels.get("strimzi.io/pool-name", meta["name"]) != meta["name"]:
            continue
        name = pvc.get("spec", {}).get("storageClassName")
        if not isinstance(name, str) or not name or entry and entry["pv_manifest"].get("spec", {}).get("storageClassName") != name:
            raise SafetyError("Captured operator StorageClass evidence is incomplete or inconsistent")
        classes.add(name)
    if len(classes) != 1:
        raise SafetyError("Captured operator StorageClass evidence is missing or ambiguous")
    return next(iter(classes))


def captured_template_storage_class(original, template, bundle):
    if original["kind"] != "StatefulSet" or not bundle:
        raise SafetyError("Empty claim template requires captured StorageClass ownership evidence")
    meta, template_meta = original["metadata"], template.get("metadata", {})
    if not template_meta.get("name"):
        raise SafetyError("Empty claim template lacks captured StorageClass ownership evidence")
    prefix = template_meta["name"] + "-" + meta["name"] + "-"
    _, claims = storage_checkpoint(bundle)
    classes = set()
    for pvc, _, entry in claims.values():
        claim_meta = pvc["metadata"]
        if claim_meta.get("namespace") != meta.get("namespace") or not re.fullmatch(re.escape(prefix) + r"[0-9]+", claim_meta["name"]) or \
                any(claim_meta.get("labels", {}).get(k) != v for k, v in template_meta.get("labels", {}).items()):
            continue
        name = pvc.get("spec", {}).get("storageClassName")
        if not isinstance(name, str) or not name or entry and entry["pv_manifest"].get("spec", {}).get("storageClassName") != name:
            raise SafetyError("Captured claim template StorageClass evidence is incomplete or inconsistent")
        classes.add(name)
    if len(classes) != 1:
        raise SafetyError("Captured claim template StorageClass evidence is missing or ambiguous")
    return next(iter(classes))


def empty_storage_configuration(original, strip_template_metadata=True, bundle=None):
    """Remove known claim prebinding, and fail closed on unknown restore sources."""
    manifest = copy.deepcopy(original)
    if manifest["kind"] == "CustomResourceDefinition":
        return manifest  # Schema property names do not request a data restore.
    sources = {"dataSource", "dataSourceRef", "volumeName", "volumeHandle", "volumeID", "volumeId",
               "snapshot", "snapshotId", "snapshotID", "snapshotName", "snapshotRef", "snapshotHandle",
               "sourceVolume", "sourceVolumeId", "sourceVolumeID", "existingVolume", "existingVolumeId",
               "restore", "restoreFrom", "restoreFromBackup", "restoreFromSnapshot", "recovery"}
    def walk(value):
        if isinstance(value, list):
            for child in value:
                walk(child)
        elif isinstance(value, dict):
            if "volumeClaimTemplates" in value:
                templates = value["volumeClaimTemplates"]
                if not isinstance(templates, list):
                    raise SafetyError("Unsupported empty storage claim template")
                for template in templates:
                    spec = template.get("spec", {})
                    if not spec.get("storageClassName"):
                        spec["storageClassName"] = captured_template_storage_class(original, template, bundle)
                    for field in ("volumeName", "dataSource", "dataSourceRef", "selector"):
                        spec.pop(field, None)
                    if strip_template_metadata:
                        meta = template.get("metadata", {})
                        for field in IDENTITY_FIELDS:
                            meta.pop(field, None)
                        annotations = meta.get("annotations", {})
                        for field in list(annotations):
                            if field.startswith(("pv.kubernetes.io/", "volume.kubernetes.io/", "volume.beta.kubernetes.io/")) or field == "kubectl.kubernetes.io/last-applied-configuration":
                                annotations.pop(field)
            if value.get("type") == "persistent-claim":
                # Strimzi persistent-claim/JBOD configuration is otherwise kept.
                if not value.get("class"):
                    value["class"] = captured_operator_storage_class(original, value, bundle)
                value.pop("selector", None)
            if any(field in value and value[field] not in (None, {}, [], "") for field in sources):
                raise SafetyError("Unsupported existing-data or snapshot source in empty storage configuration")
            for child in value.values():
                walk(child)
    walk(manifest.get("spec", {}))
    return manifest


def empty_configuration_resources(kube, bundle, check_live=False):
    skipped = {"PersistentVolume", "PersistentVolumeClaim", "VolumeSnapshot", "VolumeSnapshotContent"}
    resources = []
    for original in bundle["resources"]:
        if original["kind"] in skipped:
            continue
        manifest = empty_storage_configuration(original, bundle=bundle)
        if check_live:
            live = kube.get(original)
            if live is not None and empty_storage_configuration(live, strip_template_metadata=False, bundle=bundle).get("spec") != live.get("spec"):
                raise SafetyError("Existing controller claim template still contains an old storage source")
        resources.append(manifest)
    return resources


def validate_empty_restore(bundle):
    """Pure preflight: every future claim must resolve to a captured EBS class."""
    manifests = empty_claims(bundle) + empty_configuration_resources(None, bundle)
    classes = {x["metadata"]["name"]: x for x in bundle["resources"] if x["kind"] == "StorageClass"}
    required = set()
    def collect(value):
        if isinstance(value, list):
            for child in value:
                collect(child)
        elif isinstance(value, dict):
            if isinstance(value.get("storageClassName"), str):
                required.add(value["storageClassName"])
            if value.get("type") == "persistent-claim":
                required.add(value["class"])
            for child in value.values():
                collect(child)
    for manifest in manifests:
        if manifest["kind"] != "CustomResourceDefinition":
            collect(manifest.get("spec", {}))
    if any(not name or name not in classes or classes[name].get("provisioner") not in {"ebs.csi.aws.com", "kubernetes.io/aws-ebs"} for name in required):
        raise SafetyError("Empty restore requires every original dynamic EBS StorageClass in the checkpoint")


def restore_config(kube, bundle, replacements, reset_database_secrets=False, empty_storage=False):
    resources = empty_configuration_resources(kube, bundle) if empty_storage else bundle["resources"]
    # The coordinator sends this only after proving the original database absent.
    # Captured credentials remain in the checkpoint, never retargeted by string
    # replacement. DB recovery recreates endpoint-specific Secrets from retained credentials.
    if reset_database_secrets:
        refs = []
        for namespace, name in sorted(DATABASE_SECRETS):
            ref = {"apiVersion": "v1", "kind": "Secret", "metadata": {"name": name, "namespace": namespace}}
            live = kube.get(ref)
            if live is not None:
                original = bundle["identities"].get(identity(ref))
                if not original:
                    raise SafetyError("Database Secret UID identity is not present in the checkpoint")
                current(kube, original)
                refs.append(original)
        for ref in refs:
            kube.delete(ref)
            kube.wait(lambda ref=ref: kube.get(ref) is None, "Captured old database Secret deletion did not complete")
    ranks = {"Namespace": 0, "CustomResourceDefinition": 1, "StorageClass": 2,
             "ServiceAccount": 3, "Secret": 3, "ConfigMap": 3, "ClusterRole": 3,
             "ClusterRoleBinding": 4, "Role": 4, "RoleBinding": 4, "Service": 5,
             "MutatingWebhookConfiguration": 7, "ValidatingWebhookConfiguration": 7,
             "Deployment": 9, "StatefulSet": 9, "DaemonSet": 9, "CronJob": 9, "Job": 9,
             "Ingress": 10}
    def rank(obj):
        return 6 if essential(obj) and obj["kind"] in SCALED | {"DaemonSet"} else ranks.get(obj["kind"], 8)
    resources = sorted(resources, key=rank)
    deferred = {identity(x) for x in deferred_admission(bundle)}
    bootstrap = [x for x in resources if essential(x) and x["kind"] in SCALED | {"DaemonSet"}]
    bootstrap_waited = False
    for original in resources:
        if rank(original) > 6 and not bootstrap_waited:
            kube.wait(lambda: all(workload_ready(kube, x) for x in bootstrap), "ALB/Karpenter/Istio bootstrap controllers did not become ready")
            bootstrap_waited = True
        kind = original["kind"]
        if kind in {"PersistentVolume", "PersistentVolumeClaim", "NodeClaim", "Node", "Pod"} | AUTOSCALERS:
            continue
        if identity(original) in deferred:
            continue
        if reset_database_secrets and kind == "Secret" and (original["metadata"].get("namespace"), original["metadata"]["name"]) in DATABASE_SECRETS:
            continue
        manifest = sanitize(original)
        if kind != "Secret":
            manifest = remap(manifest, replacements)
        # Essential system controller configuration is restored without pausing.
        if not essential(manifest):
            manifest = pause_manifest(manifest)
        manifest["metadata"].setdefault("labels", {})[RESTORE_LABEL] = restoration_tag(bundle)
        if manifest["metadata"].get("namespace"):
            ensure_namespace(kube, manifest["metadata"]["namespace"])
        live = kube.get(manifest)
        if empty_storage and live is not None and empty_storage_configuration(live, strip_template_metadata=False, bundle=bundle).get("spec") != live.get("spec"):
            raise SafetyError("Existing controller claim template still contains an old storage source")
        if live is None:
            kube.create(manifest)
        elif kind in {"Namespace", "ServiceAccount"}:
            fields = {}
            for field in ("labels", "annotations"):
                wanted = manifest["metadata"].get(field, {})
                existing = live["metadata"].get(field, {})
                if any(k in existing and existing[k] != v for k, v in wanted.items()):
                    raise SafetyError("Existing namespace/service account metadata conflicts with checkpoint")
                if wanted:
                    fields["/metadata/" + field] = {**existing, **wanted}
            if kind == "ServiceAccount":
                for field in ("imagePullSecrets", "automountServiceAccountToken"):
                    if field in manifest:
                        if field in live and live[field] != manifest[field]:
                            raise SafetyError("Existing service account configuration conflicts with checkpoint")
                        fields["/" + field] = manifest[field]
            if fields:
                update(kube, reference(live), fields)
        elif kind in SCALED | {"DaemonSet", "CronJob", "Job"} and not essential(manifest):
            # Retry may pause only objects created by this checkpoint (or original
            # captured objects on an interrupted, same-cluster recovery).
            if live["metadata"].get("labels", {}).get(RESTORE_LABEL) != restoration_tag(bundle) and \
                    live["metadata"].get("uid") != captured(bundle, original)["metadata"]["uid"]:
                raise SafetyError("Existing workload belongs to a different recovery")
            update(kube, reference(live), {"/spec": pause_manifest(live)["spec"]})
        # Existing Secrets, including newly rotated DB credentials, are never applied.
        if kind == "CustomResourceDefinition":
            kube.wait(lambda manifest=manifest: any(c.get("type") == "Established" and c.get("status") == "True"
                for c in (kube.get(manifest) or {}).get("status", {}).get("conditions", [])), "CRD did not become Established")
    if not bootstrap_waited:
        kube.wait(lambda: all(workload_ready(kube, x) for x in bootstrap), "ALB/Karpenter/Istio bootstrap controllers did not become ready")


def restored_identity(live, original, bundle):
    if live is None:
        raise SafetyError("Restored workload is missing")
    if live["metadata"].get("labels", {}).get(RESTORE_LABEL) != restoration_tag(bundle) and \
            live["metadata"].get("uid") != captured(bundle, original)["metadata"]["uid"]:
        raise SafetyError("Restored workload identity mismatch")


def status_ready(live, original):
    if not live:
        return False
    kind, status = live["kind"], live.get("status", {})
    if live["metadata"].get("generation") and status.get("observedGeneration", 0) < live["metadata"]["generation"]:
        return False
    if kind in SCALED:
        desired = original.get("spec", {}).get("replicas", 1)
        return status.get("availableReplicas" if kind == "Deployment" else "readyReplicas", 0) >= desired
    if kind == "DaemonSet":
        desired = status.get("desiredNumberScheduled", 0)
        return desired > 0 and status.get("numberReady", 0) >= desired
    return True


def workload_ready(kube, original):
    return status_ready(kube.get(original), original)


def pod_ready(pod):
    return bool(pod) and not pod["metadata"].get("deletionTimestamp") and \
        pod.get("status", {}).get("phase") == "Running" and any(
            c.get("type") == "Ready" and c.get("status") == "True"
            for c in pod.get("status", {}).get("conditions", []))


def recovered_owner(kube, live, bundle, visited=None):
    """Recognize new controller UIDs through a restored ancestor, never old UID equality alone."""
    if not live or identity(live) not in bundle["identities"]:
        return False
    original = bundle["identities"][identity(live)]
    if live["metadata"].get("labels", {}).get(RESTORE_LABEL) == restoration_tag(bundle) or \
            live["metadata"].get("uid") == original["metadata"].get("uid"):
        return True
    visited = set() if visited is None else set(visited)
    uid = live["metadata"].get("uid")
    if not uid or uid in visited or len(visited) >= 16:
        return False
    visited.add(uid)
    for owner in live["metadata"].get("ownerReferences", []):
        ref = {"apiVersion": owner["apiVersion"], "kind": owner["kind"], "metadata": {"name": owner["name"]}}
        if live["metadata"].get("namespace"):
            ref["metadata"]["namespace"] = live["metadata"]["namespace"]
        parent = kube.get(ref)
        if parent and parent["metadata"].get("uid") == owner.get("uid") and recovered_owner(kube, parent, bundle, visited):
            return True
    return False


def recovered_pod_ready(kube, baseline, bundle):
    pod = kube.get(baseline["pod"])
    if not pod_ready(pod):
        return False
    owners = baseline.get("owners", [])
    actual = pod["metadata"].get("ownerReferences", [])
    if not owners:
        return not actual and recovered_owner(kube, pod, bundle)
    for original in owners:
        live = kube.get(original)
        if not recovered_owner(kube, live, bundle) or not any(
                o.get("apiVersion") == live["apiVersion"] and o.get("kind") == live["kind"] and
                o.get("name") == live["metadata"]["name"] and o.get("uid") == live["metadata"].get("uid")
                for o in actual):
            return False
    return True


def pause_failed_resume(kube, bundle, resources):
    """Best-effort containment; API loss can require a private manual inspection."""
    failed = False
    for original in deferred_admission(bundle):
        try:
            live = kube.get(original)
            if live:
                restored_identity(live, original, bundle)
                kube.delete(reference(live))
                kube.wait(lambda original=original: kube.get(original) is None, "Admission shutdown did not finish")
        except Exception:
            failed = True
    # Stop reconcilers first so they cannot undo the containment writes.
    for original in sorted(resources, key=lambda x: not reconciler(x)):
        try:
            live = kube.get(original)
            if not live:
                continue
            restored_identity(live, original, bundle)
            if original["kind"] == "HorizontalPodAutoscaler":
                kube.delete(reference(live))
            elif original["kind"] in {"ScaledObject", "ScaledJob"}:
                annotation = "autoscaling.keda.sh/paused-replicas" if original["kind"] == "ScaledObject" else "autoscaling.keda.sh/paused"
                annotations = copy.deepcopy(live["metadata"].get("annotations", {}))
                annotations[annotation] = "0" if original["kind"] == "ScaledObject" else "true"
                update(kube, reference(live), {"/metadata/annotations": annotations})
            else:
                update(kube, reference(live), {"/spec": pause_manifest(live)["spec"]})
        except Exception:
            failed = True
    try:
        kube.wait(lambda: not any(not essential(p) and pod_active(p) for p in kube.list_kind("Pod")), "Workload Pods remain after failed resume")
    except Exception:
        failed = True
    return not failed


def resume(kube, bundle, replacements=None, empty_storage=False):
    # Configuration and the database must have been verified by the coordinator.
    # Temporary Jobs never replay automatically: initialization can destroy data.
    all_resources = empty_configuration_resources(kube, bundle, check_live=True) if empty_storage else bundle["resources"]
    resources = [x for x in all_resources if not essential(x) and x["kind"] in SCALED | {"DaemonSet", "CronJob"} | AUTOSCALERS]
    # Validate the entire target set before allowing even one writer to run.
    for original in resources:
        live = kube.get(original)
        if live is not None or original["kind"] not in AUTOSCALERS:
            restored_identity(live, original, bundle)
    backends = admission_backends(bundle)
    def stage(obj):
        if gitops(obj):
            return 3
        if obj["kind"] in AUTOSCALERS | {"CronJob"}:
            return 2
        return 0 if reconciler(obj) or identity(obj) in backends else 1
    try:
        for phase in range(4):
            group = [x for x in resources if stage(x) == phase]
            for original in group:
                kind = original["kind"]
                live = kube.get(original)
                if kind in AUTOSCALERS:
                    if live is None:
                        manifest = remap(sanitize(original), replacements or {})
                        manifest["metadata"].setdefault("labels", {})[RESTORE_LABEL] = restoration_tag(bundle)
                        kube.create(manifest)
                    elif kind in {"ScaledObject", "ScaledJob"}:
                        update(kube, reference(live), {"/metadata/annotations": original["metadata"].get("annotations", {})})
                    continue
                restored_identity(live, original, bundle)
                if kind in SCALED:
                    fields = {"/spec/replicas": original.get("spec", {}).get("replicas", 1)}
                elif kind == "CronJob":
                    fields = {"/spec/suspend": original.get("spec", {}).get("suspend", False)}
                else:
                    fields = {"/spec/template/spec/nodeSelector": original.get("spec", {}).get("template", {}).get("spec", {}).get("nodeSelector", {})}
                update(kube, reference(live), fields)
            kube.wait(lambda group=group: all(workload_ready(kube, x) for x in group if x["kind"] in SCALED | {"DaemonSet"}
                and bundle.get("workload_health", {}).get(identity(x), True)),
                      "Restored workload readiness did not complete")
            if phase == 0:
                for original in deferred_admission(bundle):
                    if kube.get(original) is None:
                        manifest = remap(sanitize(original), replacements or {})
                        manifest["metadata"].setdefault("labels", {})[RESTORE_LABEL] = restoration_tag(bundle)
                        kube.create(manifest)
            if phase == 2:
                for pod in bundle.get("standalone_pods", []):
                    manifest = remap(sanitize(pod), replacements or {})
                    manifest.get("spec", {}).pop("nodeName", None)
                    if kube.get(manifest) is None:
                        manifest["metadata"].setdefault("labels", {})[RESTORE_LABEL] = restoration_tag(bundle)
                        kube.create(manifest)
                kube.wait(lambda: all(recovered_pod_ready(kube, baseline, bundle)
                    for baseline in bundle.get("pod_health", []) if baseline["ready"]),
                    "Previously ready custom/standalone Pod readiness did not complete")
    except Exception:
        if pause_failed_resume(kube, bundle, resources):
            raise SafetyError("Resume readiness failed; restored workload controllers were returned to paused state") from None
        raise SafetyError("Resume failed and pause could not be verified; inspect workload state privately") from None


def handle(request, kube=None):
    action = request.get("action")
    endpoint = request.get("endpoint")
    actions = {"inspect", "quiesce", "protect", "verify", "cleanup-loadbalancers", "cleanup-nodes",
               "validate-empty-restore", "discard-storage", "verify-discarded", "restore-empty-storage", "restore-storage", "restore-config", "resume"}
    if action not in actions or not isinstance(endpoint, str) or not endpoint.startswith("https://"):
        raise SafetyError("A supported action and HTTPS Kubernetes endpoint are required")
    kube = kube or Kube(endpoint)
    if getattr(kube, "endpoint", endpoint) != endpoint:
        raise SafetyError("Kubernetes adapter endpoint identity mismatch")
    if action == "inspect":
        return {"ok": True, "action": action, "bundle": inspect(kube, endpoint)}
    bundle = request.get("bundle")
    if not isinstance(bundle, dict) or bundle.get("version") != 1:
        raise SafetyError("A valid preservation bundle is required")
    if action not in {"restore-storage", "restore-empty-storage", "restore-config", "resume"} and bundle.get("endpoint") != endpoint:
        raise SafetyError("Source Kubernetes endpoint identity mismatch")
    if action == "validate-empty-restore":
        validate_empty_restore(bundle)
    elif action == "quiesce":
        quiesce(kube, bundle)
    elif action == "protect":
        assert_quiescent(kube, bundle)
        verify_storage(kube, bundle, retained=False)
        for entry in bundle["volumes"]:
            update(kube, captured(bundle, entry["pv_manifest"]), {"/spec/persistentVolumeReclaimPolicy": "Retain"})
        verify_storage(kube, bundle)
    elif action in {"verify", "cleanup-loadbalancers", "cleanup-nodes"}:
        assert_quiescent(kube, bundle)
        verify_storage(kube, bundle)
        if action == "cleanup-loadbalancers":
            cleanup_loadbalancers(kube, bundle)
        elif action == "cleanup-nodes":
            cleanup_nodes(kube, bundle)
        elif request.get("require_clean"):
            if kube.list_kind("Ingress") or any(x.get("spec", {}).get("type") == "LoadBalancer" for x in kube.list_kind("Service")) or kube.list_kind("NodeClaim"):
                raise SafetyError("Load balancer or NodeClaim cleanup is incomplete")
    elif action == "discard-storage":
        discard_storage(kube, bundle)
    elif action == "verify-discarded":
        verify_discarded(kube, bundle)
        if request.get("require_clean") and (kube.list_kind("Ingress") or any(x.get("spec", {}).get("type") == "LoadBalancer" for x in kube.list_kind("Service")) or kube.list_kind("NodeClaim")):
            raise SafetyError("Load balancer or NodeClaim cleanup is incomplete")
    elif action == "restore-empty-storage":
        restore_empty_storage(kube, bundle)
    elif action == "restore-storage":
        restore_storage(kube, bundle)
    elif action == "restore-config":
        replacements = request.get("network_replacements", {})
        if not isinstance(replacements, dict) or any(not isinstance(k, str) or not k or not isinstance(v, str) or not v for k, v in replacements.items()):
            raise SafetyError("Invalid network replacement mapping")
        restore_config(kube, bundle, replacements, request.get("reset_database_secrets") is True, request.get("empty_storage") is True)
    elif action == "resume":
        replacements = request.get("network_replacements", {})
        if not isinstance(replacements, dict) or any(not isinstance(k, str) or not k or not isinstance(v, str) or not v for k, v in replacements.items()):
            raise SafetyError("Invalid network replacement mapping")
        resume(kube, bundle, replacements, request.get("empty_storage") is True)
    result = {"ok": True, "action": action, "volume_count": len(bundle["volumes"])}
    if action == "resume":
        result["previously_unready"] = [{"kind": x["kind"], "namespace": x["metadata"].get("namespace", ""), "name": x["metadata"]["name"]}
            for x in bundle["resources"] if bundle.get("workload_health", {}).get(identity(x)) is False]
        result["previously_unready"] += [{"kind": "Pod", "namespace": x["pod"]["metadata"].get("namespace", ""), "name": x["pod"]["metadata"]["name"]}
            for x in bundle.get("pod_health", []) if not x["ready"]]
    return result


def main():
    try:
        request = json.load(sys.stdin)
        result = handle(request)
    except SafetyError as exc:
        json.dump({"ok": False, "error": str(exc)}, sys.stdout)
        return 1
    except Exception:
        # Never include tracebacks or subprocess output: those can contain Secrets.
        json.dump({"ok": False, "error": "Kubernetes worker failed; inspect privately on bastion"}, sys.stdout)
        return 1
    json.dump(result, sys.stdout, separators=(",", ":"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
