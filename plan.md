# Lab 2 — Terraform deployment plan

> **Implementation status.** Sections 1–5 below are fully implemented in `lab/`: a
> single `terraform apply` provisions the infrastructure and bootstraps every
> application through EC2 user data. Operational steps (waiting for bootstrap,
> retrieving generated credentials, pasting the TheHive API key, requesting the
> Community license) are documented in the [student README](README.md#finish-configuring-the-applications),
> not repeated here. Two decisions made during implementation, beyond what this plan
> specifies: guest OS firewalls (`ufw`, Windows Defender Firewall) are left disabled
> rather than configured, since this is an isolated single-student lab and the shared
> security group already governs subnet reachability; and each host gets a static
> private IP (`.10`–`.13`) instead of an AWS-assigned one, so bootstrap scripts can
> address their peers without an ordering dependency. Pinned versions: Wazuh `4.14.10`,
> TheHive `5.8.2-1` with Cassandra `4.1.12`/Elasticsearch `8.19.25`/nginx `1.31.9`,
> Caldera `5.3.0`, and `thehive4py` `2.1.0` — all overridable via `app_versions` in
> `variables.tf`.

Each student deploys and operates a separate four-machine lab from the same Terraform files. The first release creates the AWS infrastructure. Students own their AWS sessions, guest credentials, and local Terraform state. The instructor's existing Wazuh and TheHive deployment establishes an application host size of **2 vCPUs and 8 GiB**.

Wazuh and TheHive each receive one host of that size instead of sharing a single one. Each vendor asks for roughly 8 GiB for its own stack, so a shared host would place five JVM and Node services in one 8 GiB budget and in one burstable CPU credit balance. Two hosts cost the same hourly rate as one application host plus one Caldera host, so the split is free: Caldera moves onto the TheHive host, whose services stay idle between triage exercises. Both vendors also publish ready-made AWS Marketplace images, but those require a manual per-account Marketplace subscription, resolve through image name filters instead of public SSM parameters, and introduce a third guest operating system, so this lab installs both products on its own Ubuntu hosts. [Wazuh quickstart requirements](https://documentation.wazuh.com/current/quickstart.html) · [TheHive system requirements](https://docs.strangebee.com/thehive/installation/system-requirements/)

## 1. Infrastructure delivered in version 1

| Role key | Base operating system | Default EC2 type | vCPU / RAM | Encrypted gp3 root disk | Later application role |
|---|---|---|---|---|---|
| `wazuh` | Ubuntu Server 24.04 LTS | `t3a.large` | 2 / 8 GiB | 60 GiB | Wazuh all-in-one |
| `thehive` | Ubuntu Server 24.04 LTS | `t3a.large` | 2 / 8 GiB | 50 GiB | TheHive with Cassandra and Elasticsearch, plus Caldera |
| `windows` | Windows Server 2022 Full Base (Desktop Experience) | `t3a.medium` | 2 / 4 GiB | 50 GiB | Windows endpoint |
| `linux` | Ubuntu Server 24.04 LTS | `t3a.medium` | 2 / 4 GiB | 30 GiB | Linux endpoint with Suricata |

The region is an input with default `eu-central-1` (Frankfurt). Each student gets one IPv4 VPC (`10.72.0.0/24`), one subnet (`10.72.0.0/26`), one internet gateway, a subnet route table and four EC2 instances. AWS selects the subnet's Availability Zone in the chosen region. Each host gets a private IP and an auto-assigned public IPv4 for egress. Use Terraform outputs for instance IDs and private addresses.

## 2. Connectivity and ownership

| Path | AWS configuration |
|---|---|
| Any lab host → any other lab host | Use private addresses. The shared security group accepts every protocol and port from the lab subnet CIDR. Egress permits all IPv4 traffic. The AWS default network ACL allows ingress and egress. Guest OS firewalls are managed inside each machine. |
| Lab hosts → AWS services and internet | The subnet routes `0.0.0.0/0` to the internet gateway. Outbound HTTPS lets the preinstalled SSM agents register and initiate sessions. |
| Student laptop → lab hosts | AWS CLI and the Session Manager plugin, using the student's credentials. Interactive sessions supply shell access. Tunnels carry Windows RDP and Linux web console traffic. There are no internet-facing ingress rules. |

Each stack creates an EC2-trusted IAM role, attaches `AmazonSSMManagedInstanceCore`, and assigns the instance profile to all four hosts. Student operator permissions come from their own AWS account or course sandbox. Use an account boundary per student, or provision equivalent restrictions on student identities in a shared account. Resource tags and local state distinguish deployments but do not enforce IAM isolation. The deployment grants no access to an instructor identity.

Use an existing student-owned RSA key pair in the deployment region to decrypt the initial Windows Administrator password. Terraform associates it only with the Windows instance. Keep the private key on the student's laptop. The [student README](README.md) includes the SSM readiness check, shell command, Windows password retrieval, RDP tunnel, and port mappings for the future web consoles.

## 3. Implementation and infrastructure acceptance

| File | Responsibility |
|---|---|
| `lab/main.tf` | The Terraform required-provider declaration for HashiCorp AWS, and the AWS provider configuration with the region input and the shared `Lab = "SecOps lab"` default tag. |
| `lab/variables.tf` | Defaults for the deployment region, resource name identifier and EC2 key pair, plus the validated type of the machine map. |
| `lab/terraform.tfvars` | The four machine definitions, and the student's own region, name identifier and key pair values. |
| `lab/network.tf`, `lab/iam.tf` | VPC, subnet, routes, access rules, EC2 role and instance profile. |
| `lab/instances.tf`, `lab/modules/ec2/` | Resolve regional Ubuntu and Windows image IDs and call the reusable EC2 module for each role with values from the machine map. Provision an encrypted gp3 root disk and require IMDSv2. |
| `lab/outputs.tf` | Region and per-role instance IDs and private IP addresses. |

Run the CLI locally with the student's AWS profile. Check the account identity and available quota, initialize, validate, review a saved plan, and apply it. The four machines use **8 Standard On-Demand vCPUs, 190 GiB of gp3, and four public IPv4 addresses per student**. Use a separate working directory and state per stack. Review changes to AMI parameters before a later apply because a new image can replace an instance.

**Version 1 acceptance in a student account**

1. Confirm the plan creates exactly four instances in one subnet with the expected images, sizes, encrypted disks and instance profile. Confirm that only Windows has a configured EC2 launch key. The module has no application installation or guest bootstrap.
2. Confirm all four targets register with SSM. Start a Linux shell through Session Manager and sign in to Windows using RDP over an SSM tunnel.
3. Verify private connectivity using a known listening service, such as TCP 22 from Windows to Ubuntu. Confirm the shared security group allows all protocols from the subnet, has no public ingress, and the subnet uses the default ACL.
4. Verify a second plan is stable with the same AMIs and inputs. Web console login and telemetry are acceptance checks for the later application release.

## 4. Application configuration for a later release

### Wazuh server

Install the Wazuh all-in-one stack with the vendor installation assistant. Bind its dashboard on HTTPS 443 and restrict the management API on 55000 and the indexer on 9200 to local consumers. Leave agent enrollment and reporting on 1514 and 1515 reachable from the lab subnet. Configure service startup after reboot, persistent certificate/key files, and an indexer JVM heap that leaves room for the manager and the dashboard within the host's 8 GiB. Pin the Wazuh release and disable the package repositories after installation so a classroom rerun does not pull a newer version. Set index retention and size limits for Wazuh indices and for the ingested Suricata EVE data so one writer cannot consume the entire disk. Record the effective heap and retention values. [Wazuh quickstart](https://documentation.wazuh.com/current/quickstart.html)

### TheHive and Caldera host

Deploy TheHive and its compatible Cassandra and Elasticsearch versions as a single-node Compose project with persistent data volumes. Publish only its HTTPS reverse proxy on port 8443. The proxy must listen on the host's private lab address rather than `127.0.0.1`, because the Wazuh integration now posts alerts across the subnet instead of to a local socket. Keep TheHive's application port 9000 and the Cassandra and Elasticsearch ports internal to Compose. Configure service startup after reboot, persistent certificate/key files, component memory limits, and vendor-appropriate JVM heaps for the three services within the host's 8 GiB. Use the settings from the existing working deployment as the starting point and record the effective heaps. [TheHive system requirements](https://docs.strangebee.com/thehive/installation/system-requirements/) · [Tune JVM memory](https://docs.strangebee.com/thehive/operations/tune-jvm-memory/)

Provision a lab organization, student administrator, a student analyst account, and an organization-scoped Wazuh service account with alert creation permissions. Obtain and activate the applicable academic Community license before testing with the intended number of users. Choose the alert retention period to cover the last grading session. [Community license process](https://docs.strangebee.com/thehive/installation/licenses/request-a-community-license/)

Install Caldera on the same host from a version-pinned source or a course-supplied application image. Run the UI under a dedicated service account, require unique credentials, and enable service startup after reboot. Keep Caldera's own listener on loopback and publish its UI through a TLS proxy on port 8889 (the lab certificate) on the private address and loopback, so lab machines and the SSM tunnel both reach it over HTTPS inside the lab subnet. Validate the student's login over the SSM tunnel and from another lab machine. Cap the Caldera and container log sizes so they cannot fill the volume that TheHive shares. Confirm that Caldera's memory footprint and the three JVM heaps coexist, and record the application release and service status in the pilot inventory.

### Windows endpoint

Use an SSM-enabled Windows Server AMI. Set a stable student-specific hostname before enrolling the Wazuh agent. Configure the agent to reach the `wazuh` host's private IP, enable automatic service startup, and collect Security, System, and Application event channels. Inspect the agent defaults before adding channel entries to avoid collecting each event twice. For the pilot, generate a uniquely marked Windows Application event and confirm collection. Use an explicit narrow Wazuh rule for that marker if the exercise expects an alert for an informational event.

### Linux endpoint and Suricata

1. Install the Wazuh agent, Suricata and `suricata-update`. Determine the primary interface from the default route. Use its actual device name in the AF_PACKET capture configuration. Set `HOME_NET` to the lab CIDR and enable EVE JSON output including alert events.
2. Run `suricata-update` with its default ET Open source. Configure `default-rule-path: /var/lib/suricata/rules` and load `suricata.rules`. Record the feed date and checksum so a classroom rerun uses the pilot rules. Validate using `suricata -T -c /etc/suricata/suricata.yaml`; enable the service at boot, start or reload it, and verify a nonzero count of loaded rules. [Suricata quickstart](https://docs.suricata.io/en/suricata-7.0.15/quickstart.html) · [Rule management](https://docs.suricata.io/en/latest/rule-management/suricata-update.html)
3. Enroll the Wazuh agent under a unique name against the `wazuh` host's private IP. Add one `localfile` entry for `/var/log/suricata/eve.json` with `log_format` set to `json`. Verify that the agent can read the file after rotation. This sensor observes traffic on the Linux host's interface. Windows event channels provide the Windows evidence in this topology. [Wazuh network IDS integration](https://documentation.wazuh.com/current/proof-of-concept-guide/integrate-network-ids-suricata.html)

## 5. Wazuh → TheHive integration

The source article tested Wazuh **4.2.5**, TheHive **4.1.18-1**, and `thehive4py==1.8.1`. The article's exact client change is valid for that SDK. TheHive 4 public distribution has ended. For a new deployment, pilot a maintained TheHive 5.x release with a pinned v2 client and preserve the article's Wazuh integration and alert workflow. Record the exact tested versions before distributing the application configuration. A course-supplied archived image is an alternative when exact reproduction is a course requirement. [Wazuh integration article](https://wazuh.com/blog/using-wazuh-and-thehive-for-threat-protection-and-incident-response/) · [TheHive 4 availability](https://github.com/TheHive-Project/TheHive) · [TheHive maintenance windows](https://docs.strangebee.com/thehive/installation/release-and-maintenance-policy/)

| Configuration item | Planned value or behavior |
|---|---|
| Wazuh integration name | `custom-w2thive` |
| Manager configuration | One `<integration>` block in `/var/ossec/etc/ossec.conf` with the integration name, `<alert_format>json</alert_format>`, the hook URL, and service API key |
| Receiver | `https://<thehive private IP>:8443`, the TheHive proxy on the `thehive` host with a self-signed lab certificate. Read the address from the `thehive` Terraform output and treat it as an input to the integration configuration. |
| Wrapper and implementation | `/var/ossec/integrations/custom-w2thive` invokes `custom-w2thive.py` with the interpreter containing the pinned SDK. Preserve the Wazuh argument order for alert path, API key, and hook URL. |
| Credential handling | Generate the API key in TheHive and enter it on the `wazuh` host through a protected session. Restrict the manager config, integration files, and backups to their required owner/group. Keep key material out of Terraform state, EC2 user data, SSM command text, logs, and outputs. |
| Filtering | The article defaults to ordinary Wazuh rule level ≥ 0 and Suricata alert severity ≤ 3. Use these for an initial compatibility test. For class, narrow ordinary alerts to the selected lesson rules or an agreed minimum level. Identify Suricata groups by membership and require an alert record with a severity value. |
| Mapping | Preserve rule ID, description, endpoint name/ID, event timestamp, severity, and available observables. Use a deterministic TheHive `sourceRef` derived from student lab, manager, and Wazuh alert ID. A retry of the same event should produce one alert. |

**Lab-only TLS setting in the Python script's main function.** For the article's v1 client use the requested line:

```python
thive_api = TheHiveApi(url=thive, principal=thive_api_key, cert=False)
```

For the proposed v2 client, use its own constructor and port the alert model and create call to the v2 API. Test authentication, alert creation, observables, and duplicate handling together. The certificate exception applies only to this client's connection to the lab proxy on the `thehive` host, and that connection stays inside the lab subnet. A trusted lab CA bundle is the alternative when certificate validation is required. [v1 API](https://thehive-project.github.io/TheHive4py/1.x/reference/api/) · [v2 client](https://thehive-project.github.io/TheHive4py/main/reference/client/)

```python
thive_api = TheHiveApi(url=thive, apikey=thive_api_key, verify=False)
```

Validate the manager configuration before restarting Wazuh. Inspect `/var/ossec/logs/integrations.log` and the manager log for the source reference, HTTP result, and a redacted failure reason. The lesson's successful output is a TheHive **alert**. Students can import that alert into a case during triage.

## 6. Later application acceptance

| Check | Evidence to collect before classroom rollout |
|---|---|
| Infrastructure and access | Exactly four role-keyed instances, four SSM Online targets, encrypted volumes, no public ingress rules. Open all three UIs from the laptop, start an endpoint shell, and authenticate over tunneled RDP. |
| Endpoint telemetry | Both Wazuh agents show Active. Find the marked Windows event via the expected lesson rule and confirm the Linux sensor is processing packets on the selected interface. |
| Default-rule detection | Select a harmless test transaction covered by an enabled ET Open signature in the pinned rules. Record its SID and expected severity. Exercise it over the monitored interface, allowing for the rule's HOME_NET/EXTERNAL_NET direction. Match the SID and timestamp in EVE and the Wazuh alert. |
| Alert handoff | Confirm the `wazuh` host reaches port 8443 on the `thehive` private address before testing delivery, since the integration now crosses the subnet. Match the Wazuh alert ID, Linux endpoint, and SID to one TheHive alert in the student organization. Redeliver the same alert and verify the count stays at one. Confirm one below-threshold fixture is skipped and a student can open a case from the qualifying alert. |
| Sizing | Time a cold boot, dashboard login, rule reload, and alert delivery under a single student's workload on each 2 vCPU / 8 GiB application host. Record free memory and CPU credit balance on both hosts at idle and during the fixture, with Caldera running alongside TheHive. Proposed classroom target is alert visibility within 60 seconds with zero OOM kills or observed capture drops during the fixture. |
| Recovery | Reboot the stack, confirm services and agents recover, then rerun guest configuration. Check for duplicate integrations or agents and verify the existing case remains accessible. Run a second Terraform plan and check for unexpected changes. |

## 7. Cost and lifecycle

Budget per student for two Linux large instances, one Linux medium, one license-included Windows medium, four public IPv4 addresses, and 190 GiB of gp3. Giving Wazuh and TheHive a host each did not change this footprint, because Caldera shares the second large host instead of occupying a third one, and the two root volumes were resized to keep the same 190 GiB total. At $0.005 per public IPv4 address-hour, addressing adds $0.02 per running hour per student. Regional compute rates, scheduled lab hours, EBS retention, snapshots, and surplus CPU credits determine the rest. [VPC prices](https://aws.amazon.com/vpc/pricing/) · [EC2 prices](https://aws.amazon.com/ec2/pricing/on-demand/) · [EBS prices](https://aws.amazon.com/ebs/pricing/)

Students may stop the instances between sessions to retain their work. Export graded evidence before destroying a stack. Root volumes are deleted on termination. For the later application release, confirm TheHive licensing for separate student installations, record software and ET Open versions, and choose a retention period that covers grading.
