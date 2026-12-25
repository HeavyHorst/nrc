"""Run backup/deploy fixtures with real Compose rendering, without a Docker daemon."""

import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tarfile
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent


class BackupTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="nrc backup ")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.backups = self.root / "backups"
        self.volumes = ("legacy", "shared", "active-sqlite", "stopped-sqlite")
        for name in self.volumes:
            directory = self.root / "volumes" / name
            directory.mkdir(parents=True)
            (directory / "payload").write_bytes((name + " snapshot").encode())
        script = (ROOT / "docker/backup.sh").read_text()
        script = script.replace("/run/lock/nrc-backup.lock", str(self.root / "backup.lock"))
        script = script.replace("exec 9>" + str(self.root / "backup.lock"),
                                "exec 9>" + shlex.quote(str(self.root / "backup.lock")))
        script = script.replace("COMPOSE_DIR=/root/nrc", "COMPOSE_DIR=" + shlex.quote(str(self.root)))
        script = script.replace("BACKUP_ROOT=/root/backups/nrc-daily", "BACKUP_ROOT=" + shlex.quote(str(self.backups)))
        script = script.replace("deadline=$((SECONDS + 120))", "deadline=$((SECONDS + 2))")
        self.script = self.root / "backup.sh"
        self.script.write_text(script)
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        docker = bin_dir / "docker"
        docker.write_text('''#!/usr/bin/env python3
import json, os, pathlib, subprocess, sys
root = pathlib.Path(os.environ["BACKUP_TEST_ROOT"])
args = sys.argv[1:]
old_image = "sha256:" + "1" * 64
new_image = "sha256:" + "2" * 64
images_path = root / "images.json"
images = json.loads(images_path.read_text()) if images_path.exists() else {
    "websocket-server": old_image, "tailscale-proxy": old_image}
def resumed():
    (root / "stopped").unlink(missing_ok=True)
    for payload in (root / "volumes").glob("*/payload"):
        payload.write_text("changed after restart")
if args[0] == "compose":
    assert os.environ.get("COMPOSE_PROJECT_NAME") == "docker"
    if os.environ.get("BACKUP_TEST_MAINTENANCE"):
        assert "docker/docker-compose.cutover.yml" in args, "maintenance overlay was lost"
    if "ps" in args:
        if "--services" in args and os.environ.get("BACKUP_TEST_FAILURE") == "empty-services":
            sys.exit(0)
        print("websocket-server" if "--services" in args else "fixture service")
        if "--services" in args and os.environ.get("BACKUP_TEST_FAILURE") == "partial-services":
            sys.exit(13)
        if "--services" in args and os.environ.get("BACKUP_TEST_FAILURE") == "missing-stop":
            sys.exit(0)
        if "--services" in args:
            print("tailscale-proxy")
    elif "config" in args and "json" in args:
        print(json.dumps({"name": "docker", "services": {"websocket-server": {
            "image": "mutable:latest", "build": {"context": str(root)},
            "environment": {"SECRET": os.environ.get("CURRENT_CONFIG_SECRET", "literal$$VALUE")}},
            "tailscale-proxy": {"image": "proxy:latest"}}}))
    elif "stop" in args:
        (root / "stop-called").write_text(" ".join(args[args.index("stop")+1:]))
        (root / "stopped").touch()
    elif "start" in args:
        assert not (root / "switched").exists(), "old containers must not start before switch"
        (root / "start-called").write_text(" ".join(args[args.index("start")+1:]))
        resumed()
    elif "up" in args:
        assert "--no-build" in args and "never" in args
        if "/dev/null" in args:
            model = json.loads(pathlib.Path(args[args.index("-f") + 1]).read_text())
            images = {s: model["services"][s]["image"] for s in model["x-nrc-running-services"]}
            if os.environ.get("BACKUP_TEST_FAILURE") == "rollback":
                sys.exit(12)
            (root / "running-config").write_text(args[args.index("-f") + 1])
        else:
            assert (root / "stopped").exists(), "switch must happen while stopped"
            (root / "switched").touch()
            images.update({"websocket-server": new_image, "new-sidecar": new_image})
        images_path.write_text(json.dumps(images))
        resumed()
        if "/dev/null" not in args and os.environ.get("BACKUP_TEST_FAILURE") in ("switch", "rollback"):
            sys.exit(11)
elif args[:2] == ["image", "inspect"]:
    pass
elif args[0] == "ps":
    if os.environ.get("BACKUP_TEST_FAILURE") == "overlay" and "label=com.docker.compose.service=newsletter" in args:
        sys.exit(14)
    if "label=com.docker.compose.service=tailscale-proxy" in args:
        print("proxy-container")
    elif not {"label=com.docker.compose.service=" + name for name in ("newsletter", "tickets", "ticket-bot-tls")}.intersection(args):
        print("running-container")
        if "--all" in args or any(a.startswith("-") and not a.startswith("--") and "a" in a for a in args):
            print("proxy-container")
            print("stopped-container")
elif args[0] == "inspect":
    if os.environ.get("BACKUP_TEST_FAILURE") == "inspect":
        sys.exit(7)
    if "{{.State.Running}}" in args:
        assert set(args[3:]) == {"running-container", "proxy-container", "stopped-container"}
        for container in args[3:]:
            running = os.environ.get("BACKUP_TEST_FAILURE") == "different-container" and container == "proxy-container"
            print("true" if running else "false")
    elif any(".State.Running" in arg for arg in args):
        probe_path = root / "health-probes"
        probes = int(probe_path.read_text()) if probe_path.exists() else 0
        probe_path.write_text(str(probes + 1))
        failure = os.environ.get("BACKUP_TEST_FAILURE")
        unhealthy = (failure == "unhealthy" and images["websocket-server"] == new_image) or (failure == "transient-health" and probes == 0)
        print("true unhealthy" if unhealthy else "true healthy")
    elif "--format" not in args:
        data = {"Type": "volume", "Destination": "/app/data", "Name": "active-sqlite"}
        files = {"Type": "volume", "Destination": "/data/files", "Name": "shared"}
        mounts = {"websocket-server": [dict(files, Name="legacy"), data],
                  "tailscale-proxy": [dict(data, Name="legacy"), files]}
        failure = os.environ.get("BACKUP_TEST_FAILURE")
        if failure == "wrong-target":
            data["Destination"] = "/app/data-old"
        elif failure == "bind":
            files["Type"] = "bind"
        elif failure == "unnamed":
            del data["Name"]
        elif failure == "unknown-volume":
            files["Name"] = "not-in-inventory"
        elif failure == "same-volume":
            files["Name"] = data["Name"]
        elif failure == "ambiguous-mount":
            mounts["tailscale-proxy"].append(dict(files, Name="legacy"))
        containers = [{"State": {"Running": True}, "Image": image, "Mounts": mounts.get(name, []),
            "Config": {"Labels": {"com.docker.compose.service": name,
                "com.docker.compose.project.config_files":
                (root / "running-config").read_text() if (root / "running-config").exists() else ""}}}
            for name, image in images.items()]
        if failure == "missing-service":
            containers[0]["State"]["Running"] = False
        containers.append({"State": {"Running": failure == "ambiguous-service"},
                           "Config": {"Labels": {"com.docker.compose.service": "websocket-server"}},
                           "Mounts": [dict(data, Name="stopped-sqlite")]})
        print(json.dumps(containers))
    elif any("/run/nrc-maintenance" in arg for arg in args) and os.environ.get("BACKUP_TEST_MAINTENANCE"):
        print("/private/maintenance")
    elif "running-container" in args:
        print("active-sqlite\\nshared")
    if any(".Mounts" in arg for arg in args) and "stopped-container" in args:
        print("stopped-sqlite\\nshared")
elif args[:2] == ["volume", "ls"]:
    if os.environ.get("BACKUP_TEST_FAILURE") == "catalog":
        sys.exit(8)
    print("legacy\\nshared")
elif args[:2] == ["volume", "inspect"]:
    print("volume=" + args[2] + " mountpoint=" + str(root / "volumes" / args[2]))
elif args[0] == "run":
    assert (root / "stopped").exists(), "live volumes must only be copied while stopped"
    if os.environ.get("BACKUP_TEST_FAILURE") == "copy":
        sys.exit(9)
    volume = next(x.removesuffix(":/volume:ro") for x in args if x.endswith(":/volume:ro"))
    backup = next(x.removesuffix(":/backup") for x in args if x.endswith(":/backup"))
    if os.environ.get("BACKUP_TEST_FAILURE") == "late-copy" and volume == "shared":
        assert (pathlib.Path(backup) / "active-sqlite.tar").stat().st_size > 0
        sys.exit(9)
    assert "tar -cf " in args[-1], "volume copies must be uncompressed"
    subprocess.run(["tar", "-cf", str(pathlib.Path(backup) / (volume + ".tar")),
                    "-C", str(root / "volumes" / volume), "."], check=True)
else:
    raise SystemExit("unsupported fixture command")
''')
        docker.chmod(0o755)
        gzip = bin_dir / "gzip"
        gzip.write_text('''#!/usr/bin/env bash
set -euo pipefail
test ! -f "$BACKUP_TEST_ROOT/stopped"
if [[ ${BACKUP_TEST_FAILURE:-} == compression ]]; then exit 10; fi
exec /usr/bin/gzip "$@"
''')
        gzip.chmod(0o755)
        self.env = {**os.environ, "PATH": str(bin_dir) + os.pathsep + os.environ["PATH"],
                    "BACKUP_TEST_ROOT": str(self.root)}

    def run_backup(self, *args, **env):
        return subprocess.run(["bash", str(self.script), *map(str, args)], env={**self.env, **env},
                              capture_output=True, text=True)

    def prepare_deploy(self):
        config = self.root / "compose-rollback.json"
        result = self.run_backup("--prepare-deploy", config)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        model = json.loads(config.read_text())
        self.assertEqual(model["services"]["websocket-server"]["image"], "sha256:" + "1" * 64)
        self.assertNotIn("build", model["services"]["websocket-server"])
        self.assertEqual(config.stat().st_mode & 0o777, 0o600)
        # Real Compose must recover literal dollars, not reinterpret environment.
        rendered = subprocess.run([shutil.which("docker"), "compose", "--env-file", "/dev/null",
                                   "-f", str(config), "config", "--format", "json"],
                                  env={**os.environ, "VALUE": "not-the-original"},
                                  capture_output=True, text=True)
        self.assertEqual(rendered.returncode, 0, rendered.stderr)
        self.assertEqual(json.loads(rendered.stdout)["services"]["websocket-server"]["environment"]["SECRET"],
                         "literal$$VALUE")  # config re-escapes the unchanged literal dollar.
        return config

    def test_deployment_switches_directly_to_new_images(self):
        config = self.prepare_deploy()
        result = self.run_backup("--deploy", config, "websocket-server", "new-sidecar")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(json.loads((self.root / "images.json").read_text()),
                         {"websocket-server": "sha256:" + "2" * 64,
                          "tailscale-proxy": "sha256:" + "1" * 64,
                          "new-sidecar": "sha256:" + "2" * 64})
        self.assertFalse((self.root / "stopped").exists())
        self.assertEqual(len(list(self.backups.glob("*/*.tar.gz"))), len(self.volumes))
        self.assertEqual(len(list(self.backups.glob("*/pair.json"))), 1)

    def test_backup_preserves_migrated_host_overlay(self):
        result = self.run_backup(BACKUP_TEST_MAINTENANCE="1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse((self.root / "stopped").exists())
        self.assertEqual(len(list(self.backups.glob("*/*.tar.gz"))), len(self.volumes))

    def test_failed_image_switch_restores_old_images_and_keeps_snapshot(self):
        config = self.prepare_deploy()
        result = self.run_backup("--deploy", config, "websocket-server", "new-sidecar",
                                 BACKUP_TEST_FAILURE="switch")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(json.loads((self.root / "images.json").read_text()),
                         {"websocket-server": "sha256:" + "1" * 64,
                          "tailscale-proxy": "sha256:" + "1" * 64})
        self.assertFalse((self.root / "stopped").exists())
        self.assertEqual(len(list(self.backups.glob("*.partial/*.tar"))), len(self.volumes))
        # A second attempt must capture the restored config, not failed source.
        next_config = self.root / "retry/compose-rollback.json"
        result = self.run_backup("--prepare-deploy", next_config, CURRENT_CONFIG_SECRET="wrong-config")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(json.loads(next_config.read_text())["services"]["websocket-server"]["environment"]["SECRET"],
                         "literal$$VALUE")

    def test_changed_running_images_refuse_deployment_before_stop(self):
        config = self.prepare_deploy()
        images = self.root / "images.json"
        images.write_text(json.dumps({"websocket-server": "sha256:" + "3" * 64,
                                      "tailscale-proxy": "sha256:" + "1" * 64}))
        result = self.run_backup("--deploy", config, "websocket-server")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "stopped").exists())
        self.assertFalse((self.root / "switched").exists())

    def test_transient_unhealthy_status_is_allowed_to_recover_before_deadline(self):
        config = self.prepare_deploy()
        result = self.run_backup("--deploy", config, "websocket-server",
                                 BACKUP_TEST_FAILURE="transient-health")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertGreater(int((self.root / "health-probes").read_text()), 1)
        self.assertEqual(json.loads((self.root / "images.json").read_text())["websocket-server"],
                         "sha256:" + "2" * 64)

    def test_persistent_unhealthy_status_rolls_back_after_deadline(self):
        config = self.prepare_deploy()
        result = self.run_backup("--deploy", config, "websocket-server",
                                 BACKUP_TEST_FAILURE="unhealthy")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not become ready", result.stderr)
        self.assertEqual(json.loads((self.root / "images.json").read_text()),
                         {"websocket-server": "sha256:" + "1" * 64,
                          "tailscale-proxy": "sha256:" + "1" * 64})
        self.assertFalse((self.root / "stopped").exists())

    def test_failed_rollback_reports_failure_and_keeps_recovery_copies(self):
        config = self.prepare_deploy()
        result = self.run_backup("--deploy", config, "websocket-server",
                                 BACKUP_TEST_FAILURE="rollback")
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue((self.root / "stopped").exists())
        self.assertEqual(len(list(self.backups.glob("*.partial/*.tar"))), len(self.volumes))

    def test_deployment_copy_failure_restarts_old_containers_without_switch(self):
        config = self.prepare_deploy()
        result = self.run_backup("--deploy", config, "websocket-server",
                                 BACKUP_TEST_FAILURE="copy")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "stopped").exists())
        self.assertFalse((self.root / "switched").exists())

    def test_post_switch_compression_failure_does_not_revert_live_images(self):
        config = self.prepare_deploy()
        result = self.run_backup("--deploy", config, "websocket-server",
                                 BACKUP_TEST_FAILURE="compression")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "stopped").exists())
        self.assertEqual(json.loads((self.root / "images.json").read_text())["websocket-server"],
                         "sha256:" + "2" * 64)
        self.assertEqual(len(list(self.backups.glob("*.partial/*.tar"))), len(self.volumes))

    def test_archives_labelled_and_unlabelled_running_and_stopped_volumes_once(self):
        result = self.run_backup(COMPOSE_PROJECT_NAME="other")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        completed, = [p for p in self.backups.iterdir() if not p.name.endswith(".partial")]
        self.assertEqual({p.name for p in completed.glob("*.tar.gz")},
                         {name + ".tar.gz" for name in self.volumes})
        for name in self.volumes:
            with tarfile.open(completed / (name + ".tar.gz")) as archive:
                self.assertEqual(archive.extractfile("./payload").read(), (name + " snapshot").encode())
        verified = subprocess.run(["sha256sum", "-c", "SHA256SUMS"], cwd=completed,
                                  capture_output=True, text=True)
        self.assertEqual(verified.returncode, 0, verified.stderr)
        hashes = {name: hashlib.sha256((completed / (name + ".tar.gz")).read_bytes()).hexdigest()
                  for name in self.volumes}
        self.assertCountEqual((completed / "SHA256SUMS").read_text().splitlines(),
                              [f"{digest}  ./{name}.tar.gz" for name, digest in hashes.items()])
        self.assertEqual(json.loads((completed / "pair.json").read_text()), {
            "version": 1, "timestamp": completed.name,
            "data": {"volume": "active-sqlite", "sha256": hashes["active-sqlite"]},
            "files": {"volume": "shared", "sha256": hashes["shared"]},
        })
        manifest = dict(line.split("=", 1) for line in (completed / "manifest.txt").read_text().splitlines())
        self.assertEqual(manifest["volumes"].split(), sorted(self.volumes))
        self.assertFalse((self.root / "stopped").exists())
        self.assertEqual((self.root / "volumes/active-sqlite/payload").read_text(),
                         "changed after restart")

    def test_restore_refuses_incomplete_or_mismatched_metadata_before_server_scan(self):
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)
        backup = next(self.backups.glob('*/pair.json')).parent
        descriptor = backup / 'pair.json'
        pair = json.loads(descriptor.read_text())
        target = self.root / 'restored'
        for field, value, reason in [('files', None, 'files'), ('timestamp', 'wrong', 'generation'),
                                     ('files', pair['data'], 'roles'),
                                     ('data', dict(pair['data'], sha256='0' * 64), 'archive mismatch')]:
            with self.subTest(field=field, reason=reason):
                modified = pair.copy()
                if value is None:
                    del modified[field]
                else:
                    modified[field] = value
                descriptor.write_text(json.dumps(modified))
                result = subprocess.run(['python3', ROOT / 'docker/restore.py', backup, target,
                                         '--server', '/bin/false'], capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('Restore refused:', result.stderr)
                self.assertIn(reason, result.stderr)
                self.assertFalse(target.exists())
                self.assertFalse(list(self.root.glob('.restore-*')))

    def test_copy_and_compression_failures_leave_services_running_and_no_backup(self):
        for failure in ("copy", "compression", "different-container"):
            with self.subTest(failure=failure):
                result = self.run_backup(BACKUP_TEST_FAILURE=failure)
                self.assertNotEqual(result.returncode, 0)
                if failure == "different-container":
                    self.assertIn("still running", result.stderr)
                    self.assertNotIn("Backing up", result.stdout)
                self.assertFalse((self.root / "stopped").exists())
                self.assertEqual(list(self.backups.iterdir()), [])

    def test_discovery_failure_cannot_produce_a_successful_incomplete_backup(self):
        for failure in ("inspect", "catalog", "empty-services", "partial-services", "overlay",
                        "wrong-target", "bind", "unnamed", "unknown-volume", "same-volume",
                        "ambiguous-mount", "missing-service", "ambiguous-service", "missing-stop"):
            with self.subTest(failure=failure):
                result = self.run_backup(BACKUP_TEST_FAILURE=failure)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertFalse((self.root / "stop-called").exists())
                self.assertFalse(list(self.backups.rglob("*.tar.gz")))

    def test_timestamp_collision_preserves_existing_backup_before_stop(self):
        for timestamp, suffix, failure in (("20260101T000000Z", ".partial", "copy"),
                                           ("20260102T000000Z", "", "")):
            with self.subTest(suffix=suffix):
                date = self.root / "bin/date"
                date.write_text(f"#!/bin/sh\necho {timestamp}\n")
                date.chmod(0o755)
                existing = self.backups / (timestamp + suffix)
                existing.mkdir(parents=True)
                manifest = existing / "manifest.txt"
                manifest.write_text("previous backup")
                result = self.run_backup(BACKUP_TEST_FAILURE=failure)
                self.assertTrue(manifest.exists())
                self.assertEqual(manifest.read_text(), "previous backup")
                self.assertEqual(list(existing.iterdir()), [manifest])
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.root / "stop-called").exists())
                self.assertEqual(list(self.backups.glob(timestamp + "*")), [existing])


if __name__ == "__main__":
    unittest.main()
