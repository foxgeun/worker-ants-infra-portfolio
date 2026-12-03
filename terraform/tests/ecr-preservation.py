"""Exercise the ECR split with real Terraform and a local read-only ECR stub.

No AWS credentials, remote backend, or real ECR endpoint are used. Requires a
Terraform executable and an unpacked provider mirror/cache supplied explicitly.
"""
import argparse
import copy
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


NAMES = ["ant-ai", "ant-backend", "ant-frontend"]
ACCOUNT = "123456789012"
TAGS = {"Project": "worker-ants", "Environment": "dev", "ManagedBy": "Terraform"}


class EcrHandler(BaseHTTPRequestHandler):
    calls = []

    def log_message(self, *_):
        pass

    def do_POST(self):
        action = self.headers.get("X-Amz-Target", "").split(".")[-1]
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))))
        self.calls.append(action)
        if action == "DescribeRepositories":
            names = body.get("repositoryNames", NAMES)
            result = {"repositories": [{
                "repositoryName": name, "registryId": ACCOUNT,
                "repositoryArn": f"arn:aws:ecr:ap-northeast-2:{ACCOUNT}:repository/{name}",
                "repositoryUri": f"{ACCOUNT}.dkr.ecr.ap-northeast-2.amazonaws.com/{name}",
                "createdAt": 1700000000, "imageTagMutability": "MUTABLE",
                "imageScanningConfiguration": {"scanOnPush": True},
                "encryptionConfiguration": {"encryptionType": "AES256"},
            } for name in names]}
        elif action == "DescribeImages":
            result = {"imageDetails": []}
        elif action == "ListTagsForResource":
            result = {"tags": [{"Key": k, "Value": v} for k, v in TAGS.items()]}
        else:
            self.send_error(403, "Only read-only ECR calls are allowed")
            return
        raw = json.dumps(result).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/x-amz-json-1.1")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--terraform", type=Path, required=True)
    parser.add_argument("--provider-dir", type=Path, required=True)
    parser.add_argument("--evidence-dir", type=Path, required=True)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    args.evidence_dir.mkdir(parents=True, exist_ok=True)
    server = ThreadingHTTPServer(("127.0.0.1", 0), EcrHandler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    results = []
    try:
        with tempfile.TemporaryDirectory(prefix="ecr-test-") as temp:
            base = Path(temp)
            env = {k: v for k, v in os.environ.items()
                   if not k.startswith(("AWS_", "TF_"))}
            empty = base / "empty-aws-config"
            empty.write_text("")
            env.update(AWS_ACCESS_KEY_ID="offline-test-only", AWS_SECRET_ACCESS_KEY="offline-test-only",
                       AWS_CONFIG_FILE=str(empty), AWS_SHARED_CREDENTIALS_FILE=str(empty),
                       AWS_EC2_METADATA_DISABLED="true", AWS_ENDPOINT_URL="http://127.0.0.1:9",
                       CHECKPOINT_DISABLE="1", TF_IN_AUTOMATION="1")
            provider = '''provider "aws" {
  region = "ap-northeast-2"
  allowed_account_ids = null
  access_key = "offline-test-only"
  secret_key = "offline-test-only"
  skip_credentials_validation = true
  skip_region_validation = true
  skip_requesting_account_id = true
  skip_metadata_api_check = true
  endpoints { ecr = "http://127.0.0.1:PORT" }
  default_tags { tags = { Project = "worker-ants", Environment = "dev", ManagedBy = "Terraform" } }
}
'''.replace("PORT", str(server.server_port))
            versions = '''terraform {
  required_version = ">= 1.15.0, < 2.0.0"
  required_providers { aws = { source = "hashicorp/aws", version = "6.65.0" } }
}
'''

            def run(folder, label, *command, success=True):
                process = subprocess.run([str(args.terraform.resolve()), "-chdir=" + str(folder), *command],
                                         env=env, capture_output=True, timeout=120)
                log = process.stdout.decode("utf-8", errors="replace") + process.stderr.decode("utf-8", errors="replace")
                (args.evidence_dir / (label + ".log")).write_text(log, encoding="utf-8")
                if success and process.returncode:
                    raise AssertionError(f"{label} failed; see {args.evidence_dir / (label + '.log')}")
                return process.returncode, log

            def init(folder):
                run(folder, folder.name + "-init", "init", "-backend=false", "-input=false", "-no-color",
                    "-plugin-dir=" + str(args.provider_dir.resolve()))

            def plan(folder, label, *extra):
                run(folder, label, "plan", "-refresh=false", "-input=false", "-lock=false", "-no-color",
                    "-out=check.tfplan", *extra)
                _, raw = run(folder, label + "-json", "show", "-json", "check.tfplan")
                return json.loads(raw)

            source = base / "source"
            source.mkdir()
            shutil.copyfile(root / "stacks/02-eks/ecr.tf", source / "ecr.tf")
            (source / "provider.tf").write_text(provider)
            (source / "versions.tf").write_text(versions)
            instances = []
            for name in NAMES:
                instances.append({"index_key": name, "schema_version": 0, "attributes": {
                    "id": name, "name": name, "arn": f"arn:aws:ecr:ap-northeast-2:{ACCOUNT}:repository/{name}",
                    "registry_id": ACCOUNT, "repository_url": f"{ACCOUNT}.dkr.ecr.ap-northeast-2.amazonaws.com/{name}",
                    "image_tag_mutability": "MUTABLE", "force_delete": True, "region": "ap-northeast-2",
                    "image_scanning_configuration": [{"scan_on_push": True}],
                    "encryption_configuration": [{"encryption_type": "AES256", "kms_key": ""}],
                    "image_tag_mutability_exclusion_filter": [], "tags": {}, "tags_all": TAGS,
                    "timeouts": None}})
            original = {"version": 4, "terraform_version": "1.15.9", "serial": 1,
                        "lineage": "7b8b9d54-d278-40b7-8a08-62a5478ca271", "outputs": {}, "resources": [{
                            "mode": "managed", "type": "aws_ecr_repository", "name": "app_repos",
                            "provider": 'provider["registry.terraform.io/hashicorp/aws"]', "instances": instances}]}
            (source / "terraform.tfstate").write_text(json.dumps(original))
            init(source)
            preview = plan(source, "old-owner-release")
            changes = [r for r in preview.get("resource_changes", []) if r.get("mode") == "managed"]
            assert len(changes) == 3 and all(r["change"]["actions"] == ["forget"] for r in changes), \
                "The old EKS owner must forget exactly three repositories, without updating/deleting them"
            results.append("old owner releases all three with forget only")

            retained = base / "retained"
            retained.mkdir()
            definition = root / "stacks/11-container-registry"
            assert definition.is_dir(), "Retained ECR stack must exist independently of EKS"
            for path in definition.glob("*.tf"):
                if path.name != "versions.tf":
                    shutil.copyfile(path, retained / path.name)
            (retained / "versions.tf").write_text(versions)
            (retained / "offline_override.tf").write_text(provider)
            init(retained)
            # These legacy flags are used ONLY on disposable local states here.
            # No production migration automation or remote state push is executed.
            for name in NAMES:
                address = f'aws_ecr_repository.app_repos["{name}"]'
                run(source, "move-" + name, "state", "mv", "-state=terraform.tfstate",
                    "-state-out=" + str(retained / "terraform.tfstate"), address, address)
            before_attrs = {v["index_key"]: v["attributes"] for v in original["resources"][0]["instances"]}
            after = json.loads((retained / "terraform.tfstate").read_text())
            after_attrs = {v["index_key"]: v["attributes"] for r in after["resources"] for v in r["instances"]}
            assert before_attrs == after_attrs, "Migration must preserve every repository attribute and identity"
            results.append("offline transfer preserves three repository identities and all stored attributes")
            post = plan(source, "eks-after-transfer")
            assert not [r for r in post.get("resource_changes", []) if r.get("mode") == "managed"], \
                "EKS restore must not recreate or own ECR repositories"
            assert post["planned_values"]["outputs"]["ecr_repository_urls"]["value"] == {
                name: f"{ACCOUNT}.dkr.ecr.ap-northeast-2.amazonaws.com/{name}" for name in NAMES}
            results.append("EKS restore only reads existing repositories and retains the original URL output")
            teardown = plan(source, "eks-destroy-after-transfer", "-destroy")
            assert not [r for r in teardown.get("resource_changes", []) if r.get("mode") == "managed"]
            results.append("EKS destroy after transfer has no ECR managed-resource actions")
            keep = plan(retained, "retained-after-transfer")
            managed = [r for r in keep.get("resource_changes", []) if r.get("mode") == "managed"]
            assert len(managed) == 3
            for change in managed:
                detail = change["change"]
                assert detail["actions"] in (["no-op"], ["update"])
                left, right = copy.deepcopy(detail["before"]), copy.deepcopy(detail["after"])
                left.pop("force_delete", None)
                right.pop("force_delete", None)
                assert left == right, f"Unexpected migration drift: {change['address']}"
                assert detail["after"]["force_delete"] is False
            results.append("retained plan only hardens force_delete; no repository recreation or AWS attribute changes")
            code, log = run(retained, "retained-destroy-blocked", "plan", "-destroy", "-refresh=false",
                            "-input=false", "-no-color", success=False)
            assert code != 0 and "prevent_destroy" in log
            results.append("retained stack rejects repository destruction")
            # Verify the runbook's import file against an empty independent state.
            importing = base / "importing"
            importing.mkdir()
            for path in retained.glob("*.tf"):
                shutil.copyfile(path, importing / path.name)
            shutil.copyfile(definition / "import-existing.tf.example", importing / "import-existing.tf")
            init(importing)
            imported = plan(importing, "import-existing")
            managed = [r for r in imported.get("resource_changes", []) if r.get("mode") == "managed"]
            assert len(managed) == 3
            for item in managed:
                assert item["change"]["importing"]["id"] in NAMES
                assert item["change"]["actions"] in (["no-op"], ["update"])
            results.append("prepared imports adopt all three existing repositories without create/delete")
            assert EcrHandler.calls and set(EcrHandler.calls) <= {"DescribeRepositories", "DescribeImages", "ListTagsForResource"}
            results.append("provider made only read requests to the local ECR stub")
    finally:
        server.shutdown()
        server.server_close()
        (args.evidence_dir / "results.json").write_text(json.dumps(results, indent=2), encoding="utf-8")
    for item in results:
        print("PASS " + item)


if __name__ == "__main__":
    main()
