# Bridge manifests

`bin/homekit-k8s.sh` writes each bridge's Deployment (`<name>.yaml`) and PVC
(`<name>-pvc.yaml`) here on `migrate` and `update`, so the image each bridge runs is recorded
in Git. The bridges' configs and pairing state are in the PVCs, not in these files.
