# Security Policy

No technology is perfect, and Homebrew believes that working with skilled security researchers across the globe is crucial in identifying weaknesses in any technology. If you believe you've found a security issue in Homebrew, we encourage you to notify us. We welcome working with you to resolve the issue promptly. Thank you for keeping Homebrew and its users safe!

## AI Policy

AI and LLM tools may help with security research but you remain fully responsible for everything you submit. Follow our [Responsible AI Usage](https://docs.brew.sh/Responsible-AI-Usage) guidelines.

## Disclosure Policy

Let us know as soon as possible upon discovery of a potential security issue, and we'll make every effort to quickly resolve the issue. Please bear in mind we're a project run entirely by volunteers in our spare time.

Make a good faith effort to avoid privacy violations, destruction of data, and interruption or degradation of our service. Only interact with accounts you own or with our explicit permission.

Please report suspected security vulnerabilities through GitHub's private vulnerability reporting for the affected repository. For Homebrew/brew, use [the security advisory form](https://github.com/Homebrew/brew/security/advisories/new).
Complete all required fields in the form and keep your report concise.

If it's a straightforward fix: please submit a pull request on GitHub, aiming to avoid disclosing the attack in the code, subject or body.

We will respond to and fix reported, reproducible security vulnerabilities as soon as possible. A gentle reminder that we are a volunteer-run project so please cut us some slack here. Provide us a reasonable amount of time to resolve the issue before any disclosure to the public or a third-party.

## Supported Versions

Homebrew is a rolling release package manager. This means:

- only the latest release and latest commit on the `main` (or `master` if not yet migrated to `main`) branch of Homebrew/brew are supported.
- only the latest commit on the `main` (or `master` if not yet migrated to `main`) branch of all Homebrew repositories is supported.

## Threat Model

Homebrew protects the integrity of Homebrew-maintained code, official formula and cask metadata, official bottle metadata, checksum verification, update and install logic, CI and release infrastructure, build sandboxing and credential filtering.

Security issues are defects in Homebrew-maintained code or infrastructure that let an attacker violate those guarantees without already controlling the user's account, local machine, maintainer account, command line, environment or configuration.

Homebrew is designed around a single-user machine security boundary. Homebrew assumes the user running `brew` controls and trusts their own account, Homebrew prefix, cache, configuration, tap trust settings and shell environment. Shared multi-user Homebrew installations are unsupported and outside Homebrew's security boundary.

Running any `brew` command with `sudo` trusts the Homebrew prefix owner and anyone else who can modify Homebrew's code to run arbitrary code as root. They can change `bin/brew` or the code it loads before a later invocation with `sudo`, including before command-specific checks or switching users. This trust also applies to commands that only display information or subsequently run as another account. For example, if the owner adds `rm -rf /path/to/data` to `bin/brew`, the next `sudo brew ...` will run that deletion as root. Changing ownership of selected paths does not remove this trust in accounts that can still modify Homebrew itself.

Homebrew necessarily executes third-party software chosen by the user. Formulae and casks may run upstream build systems, installers and post-install commands. External taps, mirrors, wrappers and repositories configured by the user are trusted at the level the user granted them.

Adding a third-party tap with `brew tap` or inspecting it with `brew tap-info` grants no trust. With the default settings, neither command should run code from an untrusted formula, cask or external command. Please report any such execution privately.

Installing a formula or cask by its fully qualified name trusts only that item. Running `brew trust user/repository` trusts the whole tap. In both cases, [tap trust](https://docs.brew.sh/Tap-Trust) extends to future changes and allows Homebrew to run the trusted code with the user's privileges.

Homebrew's boundary for upstream software is the `brew`-managed install, post-install and test execution path. Escapes from Homebrew's intended sandboxing or credential filtering in those phases may be security issues. Once a user chooses to run installed upstream software, directly or through a Homebrew command, sandboxing and trusting that software is the user's responsibility.

## In Scope

The following sites and applications are within scope for this program:

- The `brew` package manager (Homebrew/brew)
- The Homebrew/homebrew-core and Homebrew/homebrew-cask official taps
- Homebrew-run infrastructure, including MacStadium workers and Homebrew-operated software running in cloud providers

Examples of in-scope security issues include:

- bypassing Homebrew's checksum or integrity checks for downloaded files
- running attacker-chosen code through Homebrew's trusted update or release paths, or through installation of formulae, casks or external commands from official Homebrew taps
- leaking credentials that Homebrew intentionally filters from builds or subprocesses
- [exposing credentials to other local users through process arguments](https://github.com/Homebrew/brew/security/advisories/GHSA-84q2-jjp3-fc73)
- escaping Homebrew's documented build sandbox or permission hardening
- tampering with official Homebrew metadata, bottles, releases or CI outputs
- silently treating an untrusted tap, mirror, wrapper, fork or repository as an official Homebrew source
- bypassing tap trust to load an untrusted formula, cask or external command
- escaping Homebrew's intended install, post-install or test sandboxing on supported configurations

## Not Security Issues

The following do not constitute security vulnerabilities in Homebrew:

### Attacker-Supplied Commands, Configuration or Environment

A bug triggered only by convincing a user or CI job to run a crafted `brew` command, pass crafted arguments, set crafted environment variables, edit local configuration or execute an attacker-controlled script is not a security issue. An attacker who can control those inputs can already instruct Homebrew to install or run arbitrary software.

For example, choosing to run `brew bundle check` on a `Brewfile` authorises Homebrew to evaluate it as Ruby, even when it installs nothing.

### CI Logs and Workflow Permissions

Contributors can change what their tests print, including text that GitHub Actions displays as warnings or errors. Misleading output alone is not a security issue. Report it privately if a contributor can use that output to bypass a required check or change what Homebrew publishes.

A workflow's declared permissions alone do not show that a contributor can use them. Explain who can trigger the job, whose code it runs and what that code can access. For example, [untrusted code gaining access to a workflow's credentials](https://github.com/Homebrew/brew/security/advisories/GHSA-873v-w6p6-9mfg) is in scope.

### Third-Party Taps, Mirrors, Wrappers or Repositories

A bug that depends on using a third-party tap, mirror, wrapper, fork, checkout or repository is not a Homebrew security issue unless Homebrew's own code silently treats it as official or bypasses a documented protection. For example, `brew info` can evaluate Ruby from a formula the user has trusted. Report vulnerabilities confined to a third-party tap to its maintainers.

Tap trust does not cover local Git configuration or hooks in a copied repository. If you receive a tap as an archive or filesystem copy containing a `.git` directory, [clone it with `git clone --no-local /path/to/tap clean-copy`](https://git-scm.com/docs/gitsecurityboundary) from outside the repository. Inspect only the new clone.

### Download Checksums

If a checksum mismatch stops an installation, Homebrew has rejected the download as intended. Some casks explicitly disable checksum verification with [`sha256 :no_check`](https://docs.brew.sh/Cask-Cookbook#special-value-no_check). Report it privately if Homebrew accepts a download that fails a required integrity check.

### Malicious or Vulnerable Upstream Software

Malware, unwanted behaviour, vulnerable upstream releases, malicious install scripts, vulnerable casks or dangerous upstream build systems are not Homebrew security issues by themselves. Request routine package updates, removals or URL corrections in the relevant tap's public issues or pull requests. If an attacker could take over a download URL and distribute malicious software through an official Homebrew package, report that risk privately.

### Antivirus and VirusTotal Detections

Reports based only on third-party scanner output, such as VirusTotal, Intego, ClamAV or other antivirus detections on a Homebrew-installed file, are not Homebrew security issues by themselves. File hashes and scanner result permalinks help identify the sample, but they are not sufficient evidence that it is malware. Reports need independent verification that the file is malicious and that a Homebrew-maintained security boundary was violated. To date, every Homebrew report based only on third-party antivirus detections of installed files has been a false positive. Reports from Apple's built-in macOS malware protection should be filed with Apple. We may also act on such reports if shared with Homebrew, since the signal comes from Apple itself and we have not seen false positives from it to date.

Useful supporting evidence may include reverse engineering showing malicious code or behaviour, observed malicious runtime behaviour such as network exfiltration or persistence and analysis tying the issue to Homebrew-maintained code, metadata, bottles, release infrastructure or checksum verification. Reports are not useful when they only name a detected malware family, repeat a generic malware description or use `brew install` plus a scan as the proof of concept.

### Malicious Search Advertisements

Malicious search results, sponsored links, advertisements or lookalike websites that impersonate Homebrew are not Homebrew security issues unless Homebrew-maintained infrastructure or domains are compromised. We are aware that Google sells malicious search result advertisements targeting Homebrew search terms. Homebrew does not purchase advertising; any sponsored result claiming to be Homebrew is fraudulent by definition. Homebrew cannot control or remove advertisements sold by Google or other advertising platforms. Report malicious advertisements to Google or the relevant advertising platform, not Homebrew.

### Software Not Written by Homebrew

Security vulnerabilities in software used by but not written by Homebrew are not Homebrew security issues. Report these to the affected upstream project instead.

### Local Account or Administrator Control

A report requiring the attacker to control the same user account, administrator account, shell startup files, `PATH`, Homebrew prefix, cache, lock files or repository checkout is not a security issue. Homebrew cannot defend against code already running with the user's privileges. Running `brew` with `sudo` explicitly extends trust in the prefix owner and anyone else who can modify Homebrew's code to root privileges.

For example, replacing a file in a cache you already control does not demonstrate that a download server can bypass checksum verification. Explain what access the attacker needs and what additional access they gain.

### Unsupported Configurations

Bugs that only affect Tier 2, Tier 3 or unsupported configurations described in [Support Tiers](https://docs.brew.sh/Support-Tiers) are not security issues unless they also affect Tier 1 configurations. This includes shared multi-user Homebrew installations, non-default prefixes that require source builds, unsupported operating systems, unsupported architectures, deprecated or disabled formulae, `--HEAD` installs and Homebrew installations managed by wrappers such as Nix.

### User-Run Upstream Software

Bugs in software after Homebrew has installed it are not Homebrew security issues. Homebrew may sandbox or filter credentials while it runs install, post-install and test steps, but users are responsible for deciding whether, how and where to run installed software afterwards.

This includes launching software through Homebrew commands or registering it to run automatically. Running package-provided commands with the privileges the user requested, including root, is not a Homebrew security vulnerability by itself. Homebrew's build sandbox does not confine software run this way.

For example, `sudo brew services start` runs the service as root unless configured otherwise. This requires trusting the package's service definition and the program it starts, as well as the Homebrew prefix owner.

### Local Denial of Service and Resource Exhaustion

Crashes, exceptions, hangs, high CPU usage, disk consumption or memory growth are not security issues when they only stop the current command or require attacker-controlled command-line input, configuration, package metadata from untrusted sources or local files. Report them publicly as quality bugs.

### Documentation Mismatches

Documentation not matching behaviour is not a security issue unless the documented behaviour is a security guarantee that users or callers can reasonably rely on. Otherwise, report the mismatch publicly as a documentation or behaviour bug.

### Local MCP Clients

A local client that starts [`brew mcp-server`](https://docs.brew.sh/MCP-Server) can already run `brew` as the same user. It can call tools over standard input and output without a separate login. An MCP tool's [`readOnlyHint`](https://blog.modelcontextprotocol.io/posts/2026-03-16-tool-annotations/) describes its intended behaviour. It does not sandbox commands on the user's `PATH`. A bypass of Homebrew's tap trust checks remains in scope.

### Homebrew Websites and Hosted Services

Issues that only affect brew.sh websites, brew.sh domain SPF configuration, nominal clickjacking on static GitHub Pages websites or third-party hosted web services Homebrew relies on but does not run are not Homebrew security issues. Examples of third-party hosted services include GitHub and GitHub Pages. InfluxDB analytics and other Homebrew-run infrastructure remain in scope.

Homebrew clients can submit [anonymous analytics](https://docs.brew.sh/Analytics) by design. The ability to submit an event alone does not demonstrate unauthorised access to private data or administrative functions.

## Conduct

While researching, we ask you to refrain from:

- Denial of service
- Spamming
- Social engineering (including phishing) of Homebrew maintainers or contributors
- Any physical attempts against Homebrew's machines
- Performing vulnerability research in public, such as testing discoveries by opening pull requests to Homebrew's public repositories without prior written approval
