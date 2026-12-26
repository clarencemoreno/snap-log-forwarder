# Tech debt

## Remove the interactive `DEPLOY` confirmation prompt

`deploy/cloud-shell-deploy.sh` blocks on `Type DEPLOY to continue`
before a live deploy. It adds friction and already caused a failed
run when the prompt sat past the 900s staging auto-stop (VM gone,
reservation retained). Invoking the deploy target after a dry-run
summary is already explicit intent.

Next version: remove the prompt for staging; rely on explicit target
invocation plus the dry-run summary. If a guard is still wanted for
non-staging, use an explicit `--yes` flag or `SNAP_DEPLOY_CONFIRM=1`
env opt-in instead of an interactive prompt. Tracked as OpenSpec
task 6.1 in
`openspec/changes/provision-cloud-shell-runtime-contract/tasks.md`.
