# Agent instructions for this repository

Use this workflow when the user explicitly asks you to **deploy** this repository. A review, a documentation request, a test request or a question alone does not authorize an installation.

## Ask once for SSH access

Use existing trusted SSH aliases if the user already supplied them. Otherwise ask for both in a single message:

> Send the SSH connection for A (Iran) and B (Germany). For each, give an SSH alias or user@host:port and the SSH agent, key reference or secure connection to use. Include the provider's SSH host-key fingerprint if the host is new. Use root or an account with noninteractive sudo. Keep passwords and private keys out of chat.

Use the client's secret store or a locally unlocked SSH agent. Never ask for plaintext keys, passphrases, tokens, certificates or a permanent sudo grant in chat. Verify new host fingerprints against the provider before pinning them. Never bypass host-key checking. If the user supplies a password through a private channel, use it only to establish authorized SSH access. The runner requires working batch SSH and root or noninteractive sudo.

## Do the rest

1. Read [DEPLOY.md](DEPLOY.md). Use a trusted checkout on the **operator's computer**. A is the public relay and B is the VPN exit. Use the existing fixed topology. Determine addresses, SSH ports, interface, subnet and device name automatically. Do not request settings or a second routine approval.
2. Run `python3 deploy.py --check relay-a exit-b` with the supplied SSH targets. If the check passes and deployment is requested, run `python3 deploy.py relay-a exit-b` from the same directory. On Windows use Python 3.13+ and OpenSSH, or a private Linux environment with a configured SSH agent. No server-to-server administrative SSH is needed.
3. If both hosts are already installed, verify them in place. Never replace keys, restart unrelated services, disable firewall protection, stop a port owner or remove a partially installed directory to bypass a conflict. If access, provider rules or an incompatible host blocks progress, report the exact blocker and the smallest required change. Never guess a different server or port.
4. Report the client endpoint, both service checks, live tunnel test, exit address and **private profile path**. Return only a secure local link or private transfer. Never display the profile, token, secrets or raw SSH streams. If the live test fails, report that failure explicitly. Keep the profile private even if verification fails.

The default request covers Backhaul WSS and OpenVPN TCP. It does not expose a SOCKS proxy or modify unrelated deployments. For changes to an existing pair follow the user's specific scope instead of reinstalling.
