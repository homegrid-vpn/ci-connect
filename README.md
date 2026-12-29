# HomeGrid VPN CI Connect

日本語は [README.ja.md](README.ja.md)。

> You can use this action if your HomeGrid VPN dashboard shows **CI/CD Access**. If you don't see it, please [contact us](https://www.homegrid-vpn.com/en/contact).

Temporarily connect a GitHub Actions job to devices on your LAN, or to Linux devices on HomeGrid VPN. The connection normally ends with the job. If the job stops suddenly, the connection can stay open, and ends by itself at the maximum connection time.
You do not store a VPN key in GitHub. If you use ssh, add the private key for login (the other half of the "Public key GitHub Actions uses to log in" in the dashboard) to GitHub Secrets as `DEPLOY_SSH_KEY`. The job can reach only the devices and TCP ports that you chose in the HomeGrid VPN dashboard.

Works on GitHub-hosted Ubuntu 24.04 and 26.04 runners. Self-hosted runners are not supported.

## Before you start

If you use ssh, first prepare the key for login:

1. On your computer, create a key pair without a passphrase: `ssh-keygen -t ed25519 -f deploy_key`
2. Add the private key (`deploy_key`) to GitHub Secrets as `DEPLOY_SSH_KEY`.
3. In "Settings (one time)" in the dashboard, enter the contents of the public key (`deploy_key.pub`) and the user name to log in as on the device, and save.

Then, in **CI/CD Access** in the HomeGrid VPN dashboard:

1. Register the targets. For a LAN device, enter its IP address and TCP port. For a Linux device on HomeGrid VPN, choose the device and enter the TCP port. For ssh, you can also paste the "Target's host key (public key)" (for example, the contents of /etc/ssh/ssh_host_ed25519_key.pub). Without it, ssh trusts the first key it sees, every time it connects. Once you register it, ssh checks against it on every connection. If your repository is public, register it before the first run: without it, the log, which anyone can read, shows the device's host key and its fingerprint.
2. Create an access profile (repository, branch or tag, trigger events and up to three targets). You can leave the "Workflow file" field blank.
   - If you fill it in, only that workflow can connect. If it is blank, any workflow that meets the other conditions can connect.
   - If a called workflow (`workflow_call`) makes the connection, enter the name of the file that contains the ci-connect step, not the file that calls it.
   - If you call a workflow in another repository, or from a branch or tag other than the one in the access profile, leave this field blank.
3. Check what you are allowing (who, where and how long), then choose "Allow and enable". Nothing can be reached until you do. You check again whenever you widen the permission later.
4. Copy the access profile ID. The access profile ID is not a secret.

If you use ssh, last add the public key to the device. After you register a target, "Commands to paste on the device" appears. Run the commands on the device once to add the public key. Without this, ssh stops with `Permission denied`.

- For a target that shows no commands, such as a device behind a Site Link, add the public key by following the guide.

## Use

**For ssh, start from [examples/deploy.yml](examples/deploy.yml).** It is a complete workflow with the key for login.
The short example below only shows the order of the steps. It has no key for login, so its `ssh` line stops with `Permission denied` as it is.

```yaml
jobs:
  deploy:
    runs-on: ubuntu-24.04
    permissions:
      id-token: write
      contents: read
    steps:
      - uses: homegrid-vpn/ci-connect@v1
        with:
          profile-id: YOUR_PROFILE_ID_FROM_THE_DASHBOARD
      - run: ssh -o StrictHostKeyChecking=accept-new 'deploy@<target>' 'hostname'
      - if: always()
        uses: homegrid-vpn/ci-connect/disconnect@v1
```

`hostname` only prints the device's name in the log, to show that the connection works. Once it does, replace it with the command you want to run.
The log shows the device's name. In a public repository, anyone can read it. If you do not want that, use `uptime` instead.

`profile-id` is the only input. The disconnect action has no inputs.

- Give `id-token: write` only to the job that connects. Build and test in another job.
- After you register a host key in the dashboard, replace `accept-new` with `yes` in the ssh command. With `yes`, ssh connects only to a target with a registered key. With `accept-new`, ssh trusts the first key it sees if the registration was removed, or if you wrote a name instead of the IP address.
- After the connect step, every step in the same job can reach your targets and read the temporary file described below. While connected, a step can also use `sudo` to read this connection's WireGuard private key from the runner. That key works from other places too, until the connection ends. Do not put actions you do not trust in that job. This includes the steps before the connect step: they can change the programs and settings that later steps use.
- Add the disconnect step with `if: always()`. If you forget it, the connection is closed automatically at the end of the job. Until then, the remaining steps can also reach your targets.

### Versions

`@v1` is the newest `v1.x.x` release. It is `v1.0.0` now, and it moves when we release a new `v1.x.x`.
If you want to decide which version runs, we recommend pinning it. On both lines, `homegrid-vpn/ci-connect` and `homegrid-vpn/ci-connect/disconnect`, replace `@v1` with the SHA of the same commit and add the version name after it (for example, `@<commit SHA> # v1.0.0`). A pinned version does not change until you edit it. To use the fixes in a new version, update the SHA on both lines.

## What it does

1. Gets a GitHub OIDC token for this job.
2. Creates a WireGuard key on the runner. The private key is not written to a file or to the log.
3. Asks HomeGrid VPN for a connection. HomeGrid VPN checks the token against your access profile.
4. Connects, and checks that every target answers on its TCP port.
5. Adds each "Target's host key (public key)" you registered in the dashboard to `~/.ssh/known_hosts`. For a target without one, shows the host key it sees now and its fingerprint in the log. Before you register that key, run `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the device and check that the fingerprint is the same (for another key type, use the file name shown in the log).
6. Lists the allowed targets and their ports at the end of the log. Ports not listed there cannot be reached.

It routes only the IP addresses of your targets. It does not change the runner's default route or DNS, so use IP addresses, not names, for your devices.

The disconnect action closes the connection, ends it on the HomeGrid VPN side, and deletes the files and `known_hosts` lines that were added. It never fails the job.

If `wireguard-tools` is missing, the connect action installs it from the Ubuntu archive, with the upstream version fixed. It uses no other action or download.

HomeGrid VPN records the repository, the branch or tag, the run ID, and the times of connection and disconnection. It also records the GitHub user ID (a number) of the person who started the run, the commit, the workflow file, the trigger event, the reason for a rejection, the runner's IP address and port, the assigned IP address, the WireGuard public key that the runner creates for each connection, the IP addresses and ports of the targets, and the amount of traffic. It does not record the contents of the traffic.

HomeGrid VPN keeps all of these records, except the amount of traffic, for 100 days from the connection or the rejected request, then deletes them automatically within a few days. This includes the GitHub user ID, the commit, the workflow file, the trigger event, and the reason for a rejection. In our database, we keep only the current day's total for the amount of traffic, and it is reset to zero every day at 0:00 Japan time. (While connected, the Hub also keeps a running total; see Section 2 of the privacy policy.) Deleted records can remain in recovery backups for up to 35 more days. The targets and access profiles you register are kept until you delete them. The permission history is kept for 100 days from each action, then deleted automatically within a few days. For settings such as the public key for login, see Section 3 of the privacy policy.

### The temporary file

To end the connection later, the connect action keeps a temporary value in a file in the runner's temporary directory. Every step in the same job can read the file. The value can only end this one connection. It cannot open a new one. The file is deleted when you disconnect. If HomeGrid VPN could not be told that the connection ended, the file stays, and the end of the job tries again.

### How long it takes

We made four test connections from GitHub-hosted runners to our test environment: three on `ubuntu-24.04` and one on `ubuntu-26.04`. The connect step took 22 to 68 seconds. Three of the four had the disconnect step, and it took 1 second or less. The connect step can take up to about 4 minutes, for example when a device is slow to answer.

### If you forget to disconnect

The connection is closed automatically at the end of the job. This is why the job log ends with a step that starts with "Post". If the disconnect step has already closed the connection, it does nothing.

If the end of the job cannot do this, for example because the whole runner stopped, HomeGrid VPN ends the connection when the maximum connection time of the access profile passes. After that, the devices can stay reachable for a little while until the connection is fully closed. During an outage of HomeGrid VPN, they can stay reachable longer.

## Limits

- GitHub-hosted `ubuntu-24.04` and `ubuntu-26.04` runners only, without `container:`. We have tested `ubuntu-22.04` only in our own containers, not on a GitHub-hosted runner, so it is not supported yet. We have not tested Arm runners.
- **One connection per workflow run.** A second job in the same run is rejected. Put all steps that use the targets in one job. "Re-run jobs" starts a new attempt and can connect again.
- TCP only. `ping` does not work.
- Jobs started by a pull request cannot connect. The only trigger events an access profile can allow are `push`, `workflow_dispatch`, `schedule` and `release`. You cannot choose `pull_request` or `pull_request_target`, because those jobs can run code that you have not reviewed.

## When it fails

The error in the log says what to do next. The most common ones:

| Message | What to check |
|---|---|
| This job cannot get a GitHub OIDC token | Add `id-token: write` to the `permissions` of the job. |
| HomeGrid VPN did not allow this connection | Whether your account is enabled for CI/CD Access (see the top of this page), whether CI/CD Access is enabled in the dashboard, whether the access profile is allowed, whether the repository, branch or tag, trigger event, environment and workflow file match the access profile, and the limits. Also check that no other job in the same run has connected. |
| HomeGrid VPN could not process this request because of a temporary problem on our side (HTTP 502, 503 or 504) | Wait a few minutes and re-run the job. We could not confirm whether a connection was opened. If it was, it ends by itself at the maximum connection time. You can check and disconnect it under "Active sessions" in the dashboard. |
| The tunnel did not come up | Re-run all jobs. |
| Device N did not answer | Whether the device is on, the service listens on that port, and its firewall allows the connection. For a LAN device, whether your Grid or Site Link is online. For a Linux device on HomeGrid VPN, whether its VPN is connected. |
| `Connection timed out` (from ssh) | Whether the port you registered is the same as the port in your workflow. The end of the connect step's log lists the allowed ports. |
| `Permission denied` (from ssh) | Whether the public key for login (`deploy_key.pub`) is in `~/.ssh/authorized_keys` of the user you log in as on the device, whether `DEPLOY_SSH_KEY` is the private key of the same pair, and whether the user name in your workflow is right. |
| `Host key verification failed` (from ssh) | Whether the "Target's host key (public key)" in the dashboard is the same as the key on the device. Check the key on the device itself first. If the device is right, correct the dashboard, not `known_hosts` on the runner. With `StrictHostKeyChecking=yes`, ssh also fails when no key is registered. |

For security, HomeGrid VPN does not tell the runner why a connection was rejected. The connection history in the dashboard may show the reason.

## License

[MIT](LICENSE)

HomeGrid VPN is a service provided by TASK CONNECT CO. LTD.
