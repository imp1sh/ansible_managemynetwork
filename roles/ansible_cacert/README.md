# imp1sh.ansible_managemynetwork.ansible_cacert

This role aims to make the process of certificate management as comfortable and easy as possible. This implies of course some opinionated stuff but at the same time the role tries to be flexible in its ability to reflect commonly needed attributes.
It also tries to be ephemeral, meaning that even in case of a CA private key loss or security breach, you can remove old data by setting the attribute `state: absent` and almost everything will be removed. Set state again to `present` and let it run again. All your certificates / keys will be renewed. The reason for this role is to just conveniently get certificates from a self signed and self managed CA onto your hosts. Multiple CA are supported but not sub CAs. Each host will just automatically get a **default cert** whose common name is the `inventory_hostname` from Ansible, so typically the fqdn. This role tightly integrates into the `ansible_podman` role together with its plugin system. `ansible_podman` not only delivers containers to hosts but with its plugin system and `ansible_cacert` it will fully automate the delivery of services with configuration and certificates in an ephemeral way. Worst case scenario just redeploy the whole setup. The certs will also be new but as everything is automated it should be much of a hassle. (Infrastructure as Code / IaC).
CSR will never be written but always only be in memory during ansible runs.

**Terminology:** the role distinguishes between the **default cert** (the automatic per-host server cert, CN = `inventory_hostname`) and **additional certs** (extra server certs you opt into via `cacert_additionalcerts`, e.g. wildcards). Every variable, task name and filename makes this distinction explicit so it is always clear which cert a task concerns.

**Time format:** all `not_after` / `not_before` values use relative timespecs understood by `community.crypto`: a sign (`+`/`-`) followed by combinations of `w` (weeks), `d` (days), `h` (hours), `m` (minutes), `s` (seconds). Years (`y`) and months are **not** supported — use weeks instead (e.g. `+520w` for ~10 years).

Role supports:
- Debian
- Fedora
- OpenWrt

## Requirements:

- `python3-cryptography` for handling CSR stuff on the target machine and the CA management host.
- When using OpenWrt imagebuilder support, the `ansible_openwrtimagebuilder` role must be run first to set up the imagebuilder environment.

## Upgrade notes: task-flow rework (non-breaking)

No user-facing variable was renamed or removed. Generated filenames and paths are unchanged. What you may notice on the first run after upgrading:

- **Client PKCS#12 bundles are rebuilt once.** They are now created by `community.crypto.openssl_pkcs12` instead of the `openssl` CLI. After that they only change when the cert or key changes.
- **Invalid existing certificates are replaced.** A cert file that is not valid PEM (e.g. a DER cert left by OpenWrt's uhttpd) is treated as missing and re-issued instead of crashing the run.
- **Per-entry client cert settings are now honoured.** `type`, `bitsize`, `curve`, `passphrase` and `pkcs12` set on a single `cacert_clientcerts` entry used to be ignored in favour of the global `cacert_clientcert_*` values. If you set them, the key is regenerated once to match.
- **`state: absent` cleans up more.** A client cert with `state: absent` no longer generates a new cert first, and its private key is removed too. A CA with `state: absent` also removes the client certs and k8s Secrets it issued.
- **k8s settings are validated up front.** If any cert has a `k8s_namespace` or a k8s-only cert list is set, the run fails early unless `cacert_k8s_api_url`, `cacert_k8s_api_token` and `cacert_k8s_ca_b64` are all set.
- Internal facts that were never documented as an interface (`cacert_filename_client*_suffix`, `stat_certificate_ca`, `stat_certificate_client`, ...) are gone. Use the documented `cacert_path_*` / `cacert_filename_*` facts.

## Migration from `cacert_servercert_*` (breaking)

Before this release the per-host server cert was controlled by `cacert_servercert_*` and `cacert_serverkey_*` variables. Those have been renamed to `cacert_defaultcert_*` and `cacert_defaultkey_*` to distinguish them clearly from the new `cacert_additionalcerts` feature. To upgrade, rename your variables:

| Old | New |
| - | - |
| `cacert_servercert_additionalhosts` | `cacert_defaultcert_additionalhosts` |
| `cacert_servercert_additionalpaths` | `cacert_defaultcert_additionalpaths` |
| `cacert_servercert_altnames` | `cacert_defaultcert_altnames` |
| `cacert_servercert_bitsize` | `cacert_defaultcert_bitsize` |
| `cacert_servercert_common_name` | `cacert_defaultcert_common_name` |
| `cacert_servercert_country_name` | `cacert_defaultcert_country_name` |
| `cacert_servercert_curve` | `cacert_defaultcert_curve` |
| `cacert_servercert_email_address` | `cacert_defaultcert_email_address` |
| `cacert_servercert_force` | `cacert_defaultcert_force` |
| `cacert_servercert_locality_name` | `cacert_defaultcert_locality_name` |
| `cacert_servercert_not_after` | `cacert_defaultcert_not_after` |
| `cacert_servercert_not_before` | `cacert_defaultcert_not_before` |
| `cacert_servercert_organization_name` | `cacert_defaultcert_organization_name` |
| `cacert_servercert_organizational_unit_name` | `cacert_defaultcert_organizational_unit_name` |
| `cacert_servercert_passphrase` | `cacert_defaultcert_passphrase` |
| `cacert_servercert_state_or_province_name` | `cacert_defaultcert_state_or_province_name` |
| `cacert_servercert_type` | `cacert_defaultcert_type` |
| `cacert_serverkey_additionalpaths` | `cacert_defaultkey_additionalpaths` |

The generated cert/key filenames are unchanged for the default cert (still `<cakey>_<inventory_hostname>_<tag>.pem`), so existing deployments keep working without re-issuing certificates. To opt out of the default cert entirely on a host, set `cacert_defaultcert_state: "absent"`.

## Variables
| Variable Name | Purpose | Default | Type | Mandatory |
| - | - | - | - | - |
| cacert_ca_manager_host | Hostname where CA data is stored. Keep this host secure. Must be a hostname that ansible will accept for `delegate_to:`. | - | String | Yes |
| cacert_cacert_additionalpaths | Optional list of additional paths where CA certificates should be copied. Each entry: dest, state, user, group. | - | List | No |
| cacert_additionalcerts | Optional list of **additional server certs** (e.g. wildcards) beyond the default cert. Each entry: id (mandatory, stable slug for filenames), common_name (mandatory), state, altnames, not_after, not_before, type, bitsize, curve, passphrase, force, organization_name, organizational_unit_name, country_name, state_or_province_name, locality_name, email_address, additionalpaths, key_additionalpaths. Unset fields inherit from the `cacert_defaultcert_*` scalars. | [] | List | No |
| cacert_browser_trust | Deploy Firefox/LibreWolf enterprise policies to trust the system CA store. | true | Boolean | No |
| cacert_cas | Dictionary of CA definitions. Each key is a CA identifier, value contains CA configuration: state, common_name, country_name, email_address, organization_name, organizational_unit_name, state_or_province_name, locality_name, not_after, not_before, key (dict with type, backup, passphrase, curve, etc.), cert (dict with backup). See example below. | {} | Dict | Yes |
| cacert_clientcert_bitsize | Key size in bits for client certificates. | 4096 | Integer | No |
| cacert_clientcert_curve | Curve name for ECC client certificates. | - | String | No |
| cacert_clientcert_force | Force regeneration of client certificates even if unchanged. | false | Boolean | No |
| cacert_clientcert_not_after | Validity period end for client certificates. | +54w | String | No |
| cacert_clientcert_not_before | Validity period start for client certificates. | -1d | String | No |
| cacert_clientcert_passphrase | Optional passphrase for client certificate private keys. | - | String | No |
| cacert_clientcert_pkcs12 | Generate a PKCS#12 bundle (.p12) alongside cert+key for browser import. | true | Boolean | No |
| cacert_clientcert_pkcs12_passphrase | Passphrase protecting the PKCS#12 bundle. Empty string = no password. Vault this for production use. | "" | String | No |
| cacert_clientcert_type | Key type for client certificates (RSA or ECC). | RSA | String | No |
| cacert_clientcerts | Optional list of client certificate definitions. Each entry: common_name, dest (mandatory), state, user, group, not_after, not_before, type, bitsize, curve, passphrase, force, pkcs12 (bool), pkcs12_passphrase, k8s_namespace, additionalhosts. Unset fields inherit from the `cacert_clientcert_*` scalars. | [] | List | No |
| cacert_defaultcert_additionalhosts | Optional list of additional hosts where the **default cert** should be copied. Each entry: targethost, targethostpath, targethostuser, targethostgroup, state, alsokey (bool). | - | List | No |
| cacert_defaultcert_additionalpaths | Optional list of additional paths where the **default cert** should be copied. Each entry: dest, state, user, group. | - | List | No |
| cacert_defaultcert_altnames | Optional list of Subject Alternative Names (SAN) for the **default cert**. Each entry: name, prefix (e.g., "DNS"). | - | List | No |
| cacert_defaultcert_bitsize | Key size in bits for the **default cert**. | 4096 | Integer | No |
| cacert_defaultcert_common_name | Common name for the **default cert**. | inventory_hostname | String | No |
| cacert_defaultcert_country_name | Country name for the **default cert**. | - | String | No |
| cacert_defaultcert_curve | Curve name for ECC **default cert** (e.g., "secp384r1"). | - | String | No |
| cacert_defaultcert_email_address | Email address for the **default cert**. | - | String | No |
| cacert_defaultcert_force | Force regeneration of the **default cert** even if unchanged. | false | Boolean | No |
| cacert_defaultcert_locality_name | Locality name for the **default cert**. | - | String | No |
| cacert_defaultcert_not_after | Validity period end for the **default cert** (e.g., "+120w"). | +52w | String | No |
| cacert_defaultcert_not_before | Validity period start for the **default cert** (e.g., "-2d"). | -1d | String | No |
| cacert_defaultcert_organization_name | Organization name for the **default cert**. | - | String | No |
| cacert_defaultcert_organizational_unit_name | Organizational unit name for the **default cert**. | - | String | No |
| cacert_defaultcert_passphrase | Optional passphrase for the **default cert** private key. | - | String | No |
| cacert_defaultcert_state | Lifecycle state of the **default cert**. Set to `absent` to skip generating and to remove the default cert on a host. | present | String | No |
| cacert_defaultcert_state_or_province_name | State or province name for the **default cert**. | - | String | No |
| cacert_defaultcert_type | Key type for the **default cert** (RSA or ECC). | RSA | String | No |
| cacert_defaultkey_additionalpaths | Optional list of additional paths where the **default cert** private key should be copied. Each entry: dest, state, user, group. | - | List | No |
| cacert_k8s_ca_file | Controller-side file the decoded `cacert_k8s_ca_b64` is written to for API TLS verification. | /tmp/cacert_k8s_ca.pem | String | No |
| cacert_deployroot | Base path prefix for certificate and key files. Used for OpenWrt imagebuilder support. Automatically set by `ansible_openwrtimagebuilder` role. | "/" | String | No |
| cacert_runimagebuilder | Flag indicating if running in OpenWrt imagebuilder mode. Must be set to `true` manually when using imagebuilder. When true, skips package installation and trust store updates. | false | Boolean | No |
| cacert_tag_certificate | Filename tag for certificates. | certificate | String | No |
| cacert_tag_clientcert | Filename tag for client certificates. | clientcert | String | No |
| cacert_tag_clientkey | Filename tag for client keys. | clientkey | String | No |
| cacert_tag_privatekey | Filename tag for private keys. | privatekey | String | No |

**Note:** OS-specific variables (like `cacert_command_updatetruststore`, `cacert_openssl_path_*`, `cacert_packages`) are automatically set based on the target OS and should not be manually configured. These paths are automatically prefixed with `cacert_deployroot` to support OpenWrt imagebuilder scenarios.

## Dynamic vars
Variables created by the role during execution. Do not set these manually.
| Variable Name | Purpose | Type |
| - | - | - |
| cacert_ca_cert | CA certificate created/read by the role. Contains the certificate content. | Dict (from ansible register) |
| cacert_ca_cert_existing | Contents of existing CA certificate when present. | Dict (from ansible register) |
| cacert_ca_csr | Certificate Signing Request created for CA certificate. | Dict (from ansible register) |
| cacert_ca_privatekey | CA private key created/read by the role. | Dict (from ansible register) |
| cacert_clientcert_result | Client certificate created/signed by the role. | Dict (from ansible register) |
| cacert_defaultcert_existing | Contents of existing default cert when present. | Dict (from ansible register) |
| cacert_defaultkey_existing | Contents of existing default cert private key when copying to additional hosts. | Dict (from ansible register) |
| cacert_filename_cacert | Generated filename for CA certificate. | String |
| cacert_filename_cakey | Generated filename for CA private key. | String |
| cacert_filename_clientcert | Generated filename for client certificate. | String |
| cacert_filename_clientkey | Generated filename for client private key. | String |
| cacert_filename_clientpkcs12 | Generated filename for client PKCS#12 bundle. | String |
| cacert_filename_defaultcert | Generated filename for the default cert. | String |
| cacert_filename_defaultkey | Generated filename for the default cert private key. | String |
| cacert_path_cacert | Full path to CA certificate on CA manager host. | String |
| cacert_path_cacert_targethost | Full path to CA certificate on target host. | String |
| cacert_path_cakey | Full path to CA private key on CA manager host. | String |
| cacert_path_clientcert | Full path to client certificate. | String |
| cacert_path_clientkey | Full path to client private key. | String |
| cacert_path_clientpkcs12 | Full path to client PKCS#12 bundle. | String |
| cacert_path_defaultcert | Full path to the default cert. | String |
| cacert_path_defaultkey | Full path to the default cert private key. | String |

## Basic information

This role will affect the following hosts:
- `cacert_ca_manager_host`: User defined var that will specify the host the CA is being managed on aka *CA Manager Host*
- *Ansible target hosts*, i.e. the hosts the playbook will run on. They will automatically get the CA certificates installed as well as the default cert. Optionally they can get a client cert by using the `cacert_clientcerts` variable.
- Default cert additional hosts, defined in `cacert_defaultcert_additionalhosts`. You might want to have the default cert on other hosts as well. Use `cacert_defaultcert_additionalhosts` for that.

For the CA manager host the idea is to have a dedicated extra hardened maybe air gapped CA management host. In case you plan to go with decent security you will want to use that kind of concepts. Just set

```yaml
cacert_ca_manager_host: "myhostname.example.com"
```
This can of course also be the ansible management host but I strongly suggest not to put any of that data into git repo that syncs with any web based service. Again for securities sake. 

## Basic workflow

Task files (all under `tasks/`):

| File | Purpose |
| - | - |
| `main.yml` | Validation, CA manager + target OS paths (resolved once), packages, browser policies, k8s connection prep, loop over `cacert_cas`. |
| `checks.yml` | Input validation. |
| `ca_instance.yml` | Per CA: paths, CA key/cert, trust store, default cert, additional certs, client certs, k8s-only certs. |
| `ca_instance_cakey.yml` / `ca_instance_cacert.yml` | CA private key and self-signed CA cert on the CA manager host. |
| `ca_instance_cacert_targethost.yml` | CA cert into the target trust store (+ additional paths). |
| `ca_instance_browser_trust.yml` / `ca_instance_browser_trust_import.yml` | Firefox/LibreWolf policies and NSS profile discovery (once per host) / per-CA NSS import. |
| `ca_instance_onecert.yml` | Generic server cert pipeline (default cert and every additional cert). |
| `ca_instance_defaultcert_additional_hosts*.yml` | Copy the default cert (and optionally its key) to other hosts. |
| `ca_instance_clientcert.yml` | Client key, cert and PKCS#12 bundle; includes additional-host and k8s distribution. |
| `ca_instance_clientcert_additional_hosts*.yml` | Copy the PKCS#12 bundle to other hosts and import it into NSS. |
| `ca_instance_k8s_prepare.yml` / `ca_instance_k8s_secret.yml` | Validate k8s vars and write the CA file once / create or delete one TLS Secret. |
| `ca_instance_k8s_cert.yml` | Generic pipeline for k8s-only server and client certs. |

Existing certificates are only reused when they are valid PEM; anything else (e.g. a DER file left behind by another tool) is treated as missing and replaced.

```mermaid
flowchart TD
    Start([main.yml]) --> Checks[checks.yml]
    Checks --> OSVars[Resolve CA manager + target OS paths once]
    OSVars --> Pkgs{Imagebuilder?}
    Pkgs -->|No| InstallPkgs[Install python3-cryptography]
    Pkgs -->|Yes| Browser
    InstallPkgs --> Browser[Browser policies + NSS discovery]
    Browser --> K8sPrep{k8s configured?}
    K8sPrep -->|Yes| K8sPrepTasks[Validate vars, write CA file]
    K8sPrep -->|No| LoopCA
    K8sPrepTasks --> LoopCA[Loop cacert_cas: ca_instance.yml]
    LoopCA --> CAKey[CA key + CA cert on CA manager]
    CAKey --> Trust[CA cert into target trust store + NSS import]
    Trust --> Default[Default cert via onecert pipeline]
    Default --> DefaultHosts[Default cert/key to additional hosts]
    DefaultHosts --> Additional[Additional certs via onecert pipeline]
    Additional --> Client[Client certs: key, cert, PKCS#12, additional hosts]
    Client --> K8sOnly[k8s-only server/client certs]
    K8sOnly --> More{More CAs?}
    More -->|Yes| LoopCA
    More -->|No| Handler[Handler: update trust store]
```

## Basic Ansible
The idea is to define an amount of CAs
```yaml
# CACERT ROLE
cacert_ca_manager_host: "myhostname.example.com"
cacert_cas:
  main0_rsa:
    state: "present"
    common_name: "Libcom.de root Certificate Authority"
    country_name: "DE"
    email_address: "camanager@example.com"
    organization_name: "Libcom.de"
    organizational_unit_name: "CA Managers"
    state_or_province_name: "Titz"
    locality_name: "Ottweiler"
    not_after: "+520w"
    not_before: "-2d"
    key:
      type: "RSA"
      backup: True
      passphrase: !vault |
            $ANSIBLE_VAULT;1.1;AES256
            36656539323063636134666637623863323566353434303739303837366433363033336634613166
            [...]
            3663336466346139353037316664636434616561663264393065
    cert:
      backup: True
  main1i_ecc:
    state: present
    common_name: "Libcom.de root CA (ECC alternative)"
    country_name: "DE"
    email_address: "jochen@libcom.de"
    organization_name: "Libcom.de"
    organizational_unit_name: "CA Managers"
    state_or_province_name: "Titz"
    locality_name: "Ottweiler"
    not_after: "+520w"
    not_before: "-2d"
    key:
      type: "ECC"
      curve: secp384r1
      backup: True
      passphrase: !vault |
            $ANSIBLE_VAULT;1.1;AES256
            36656539323063636134666637623863323566353434303739303837366433363033336634613166
            [...]
            3663336466346139353037316664636434616561663264393065
```

The resulting CA certs will not only be on the CA management host but also installed onto each host this Ansible role will run on. The CAs private key will only be on the CA management host and will have 0600 mode for security reasons.

**Trust Store Updates**: On Debian and Fedora systems, the role automatically runs the appropriate trust store update command (`update-ca-certificates` for Debian, `update-ca-trust extract` for Fedora) after installing CA certificates. This step is skipped for OpenWrt (which doesn't have a standard trust store update mechanism) and when running in imagebuilder mode (where trust store updates are not applicable).

The following settings normally done in ansible on group basis to avoid redundancy. Here you can make global settings on what settings to use for the default cert. If you don't specify it will be RSA 4096 bit by default. Role also supports eliptic curve.
```
cacert_defaultcert_organization_name: "Libcom.de"
cacert_defaultcert_organizational_unit_name: "DevOps"
cacert_defaultcert_country_name: "DE"
cacert_defaultcert_state_or_province_name: "Ottweiler"
cacert_defaultcert_email_address: "defaultcert_manager@example.com"
cacert_defaultcert_not_after: "+120w"
cacert_defaultcert_not_before: "-2d"
#cacert_defaultcert_bitsize: 4096
#cacert_defaultcert_type: "rsa"
#cacert_defaultcert_curve: 
  #cacert_defaultcert_passphrase: !vault |
  #          $ANSIBLE_VAULT;1.1;AES256
  #          31636364653837643739666264343662316430646536313766303265623139656438656664306436
  #          [...]
  #          6462363132653932353963333665336434393035633565656337
```

## Multiple CAs

You can define more than one CA in `cacert_cas` (e.g. an RSA root and an ECC root for algorithm agility). The role iterates over every CA and, **for each CA**, issues the full set of certs on every target host:

- the **default cert** (one per CA),
- every **additional cert** in `cacert_additionalcerts` (one per CA per entry),
- every **client cert** in `cacert_clientcerts` (one per CA per entry).

There is **no per-cert CA binding**: a cert spec cannot ask to be signed by a specific CA. With N CAs you therefore get N copies of each cert, distinguished only by the CA-identifier filename prefix (`<cakey>_<id>_<tag>.pem`). Each copy is signed by a different CA.

This is deliberate when you want redundant chains (clients pick whichever CA they trust), but it multiplies the issued artefacts linearly with the number of CAs. If you only ever use one CA, the multiplier is invisible. Selective signing ("this additional cert should be signed by CA X only") is not implemented today; a future `ca:` key on each cert spec would add it.

## OS-Specific Paths

The role automatically sets certificate and key paths based on the target OS:

- **Debian**: CA certificates go to `/usr/local/share/ca-certificates`, default/additional/client certs to `/etc/ssl/certs`, keys to `/etc/ssl/private`
- **Fedora**: CA certificates go to `/etc/pki/ca-trust/source/anchors/`, default/additional/client certs to `/etc/pki/tls/certs`, keys to `/etc/pki/tls/private/` or `/etc/ssl/private`
- **OpenWrt**: CA certificates and default/additional/client certs go to `/etc/ssl/certs`, keys to `/etc/ssl/private` or `/etc/ssl/ca/private`

All paths are automatically prefixed with `cacert_deployroot` (defaults to `"/"`), which allows the role to work with OpenWrt imagebuilder by deploying files to the imagebuilder's files directory instead of the live system.

## OpenWrt Imagebuilder Support

This role supports OpenWrt imagebuilder scenarios through integration with the `ansible_openwrtimagebuilder` role. When running in imagebuilder mode:

- Certificate and key files are deployed to the imagebuilder's files directory instead of the live system
- Package installation is skipped (packages will be included in the image during build)
- Trust store updates are skipped (not applicable for image preparation)

**Example playbook for imagebuilder:**
```yaml
- name: Build OpenWrt image with certificates
  hosts: openwrt_imagebuilder
  vars:
    ansible_distribution: OpenWrt
    ansible_os_family: OpenWrt
    cacert_runimagebuilder: true  # Enable imagebuilder mode
    cacert_ca_manager_host: "ca.example.com"
    cacert_cas:
      main_ca:
        state: "present"
        common_name: "My CA"
        # ... other CA config ...
  tasks:
    - name: Prepare imagebuilder
      ansible.builtin.import_role:
        name: imp1sh.ansible_managemynetwork.ansible_openwrtimagebuilder
        tasks_from: prepare
    
    - name: Deploy certificates to image
      ansible.builtin.import_role:
        name: imp1sh.ansible_managemynetwork.ansible_cacert
    
    - name: Build image
      ansible.builtin.import_role:
        name: imp1sh.ansible_managemynetwork.ansible_openwrtimagebuilder
        tasks_from: build
```

**Note:** The `ansible_openwrtimagebuilder` role automatically sets `cacert_deployroot` to point to the imagebuilder's files directory. You must manually set `cacert_runimagebuilder: true` in your playbook to enable imagebuilder mode.

## Default cert and Client certs
For each ansible host there will be one default cert so you don't have to manually define it but you can define `cacert_defaultcert_altnames` in order to get additional altnames (SAN). The default cert will automatically land on each target host at the OS-specific paths mentioned above. In some cases you may want to have the cert also to be in a different spot on the Ansible target machine. The following example shows placements for PowerDNS Authoritative and PostgreSQL in podman containers.
```yaml
cacert_cacert_additionalpaths:
  - dest: "/mnt/cntr/unsynced/pdnsauth/0"
    state: "present"
    user: "953"
    group: "953"
  - dest: "/mnt/cntr/unsynced/psql/0/data"
    state: "present"
    user: "999"
    group: "999"
cacert_defaultcert_additionalpaths:
  - dest: "/mnt/cntr/unsynced/psql/0/data"
    state: "present"
    user: "999"
    group: "999"
cacert_defaultkey_additionalpaths:
  - dest: "/mnt/cntr/unsynced/psql/0/data"
    state: "present"
    user: "999"
    group: "999"
cacert_defaultcert_altnames:
  - name: "psql0.example.com"
    prefix: "DNS"
  - name: "psql0"
    prefix: "DNS"
  - name: "psqlmaster.example.com"
    prefix: "DNS"
```
The state attributes are optional and will default to `present`.

To opt out of the default cert on a host (e.g. when you only want additional certs), set:
```yaml
cacert_defaultcert_state: "absent"
```

## Additional certs
Beyond the automatic default cert, you can request extra server certs via `cacert_additionalcerts`. Typical use case: wildcard certificates for a reverse proxy (e.g. traefik). Each entry requires a stable `id` (used in the generated filename) and a `common_name`; everything else inherits from the `cacert_defaultcert_*` scalars or defaults to sane values.

```yaml
cacert_additionalcerts:
  - id: "wildcard_lpv4"
    common_name: "*.lpv4.net"
    altnames:
      - name: "*.lpv4.net"
        prefix: "DNS"
    additionalpaths:
      - dest: "/mnt/cntr/unsynced/traefik/0/etc"
        state: present
        user: root
        group: root
    key_additionalpaths:
      - dest: "/mnt/cntr/unsynced/traefik/0/etc"
        state: present
        user: root
        group: root
  - id: "wildcard_libcom"
    common_name: "*.libcom.de"
    altnames:
      - name: "*.libcom.de"
        prefix: "DNS"
    additionalpaths:
      - dest: "/mnt/cntr/unsynced/traefik/0/etc"
        state: present
        user: root
        group: root
    key_additionalpaths:
      - dest: "/mnt/cntr/unsynced/traefik/0/etc"
        state: present
        user: root
        group: root
```

Generated filenames follow the same scheme as the default cert: `<cakey>_<id>_<tag>.pem` (e.g. `libcom_root_wildcard_lpv4_certificate.pem`). The certs land in the OS-specific server-cert directory (`/etc/ssl/certs` on Debian) plus any `additionalpaths` you specify.

Rules enforced by `checks.yml`:
- `id` is mandatory, non-empty, and must not equal `inventory_hostname` (reserved for the default cert).
- `id`s must be unique across all additional certs.
- `common_name` is mandatory.
- `state` (if set) must be `present` or `absent`.

Set `state: absent` to remove an additional cert and its key; the role cleans up `additionalpaths` copies too.

## Client cert additional hosts

Each entry in `cacert_clientcerts` may optionally define an `additionalhosts` list to distribute the generated PKCS#12 bundle to other hosts and import it into a user's NSS database (so Chromium/Firefox pick it up automatically without manual browser import).

```yaml
cacert_clientcerts:
  - common_name: "alice"
    dest: "/etc/pki/tls/private"
    state: "present"
    pkcs12_passphrase: !vault |
          $ANSIBLE_VAULT;1.1;AES256
          ...
    additionalhosts:
      - targethost: "workstation.example.com"
        targethostpath: "/home/alice/.pki"
        targethostuser: "alice"
        targethostgroup: "alice"
        state: "present"
        nss_import: true   # default; set false to only copy the .p12 without NSS import
```

Schema for each `additionalhosts` entry:

| Field | Purpose | Default |
| - | - | - |
| `targethost` | Inventory hostname receiving the bundle (mandatory). | - |
| `targethostpath` | Directory to place the `.p12` (e.g. `/home/alice/.pki`). | - |
| `targethostuser` | Owning unix user; also whose NSS database is targeted. | - |
| `targethostgroup` | Owning unix group. | - |
| `state` | `present` or `absent`. | `present` |
| `nss_import` | Run `pk12util -i` into `sql:<targethostpath>/nssdb` so Chrome/Firefox auto-load the client cert. | `true` |

Each client cert item MUST define its own `pkcs12_passphrase` (vault-encrypted). There is no top-level fallback for the per-item passphrase since the move to per-user bundles; an unset passphrase yields an empty import password.

### Fact-gathering requirement for delegated hosts

The NSS-tooling package name is selected via `hostvars[targethost].ansible_os_family` (`nss-tools` on RedHat-family, `libnss3-tools` on Debian-family). That fact only exists once Ansible has gathered facts for the host — either because the host was in the playbook's `hosts:` (or `-l` limit), or because facts were loaded from the cache (`fact_caching` in `ansible.cfg`).

When the playbook is run with `-l` restricting to only the CA manager host (e.g. `-l e14.example.com`), delegated target hosts have no facts and the package task raises:

```
object of type 'HostVarsVars' has no attribute 'ansible_os_family'
```

The role handles this transparently: `ca_instance_clientcert_additional_hosts_instance.yml` runs an `ansible.builtin.setup` task (with `gather_subset: min`) on the delegated host when `ansible_os_family` is not yet known. This means you CAN run the playbook limited to a single host and the delegated hosts will still receive their bundles and NSS imports — facts are gathered lazily on demand.

Three equivalent ways to run, all of which now work:

```bash
# 1. Limit to the CA manager host only — facts for target hosts are gathered on demand
ansible-playbook cacert.yml -l e14.example.com --ask-vault-pass

# 2. Limit to CA manager + all target hosts — facts already present, setup task is a no-op
ansible-playbook cacert.yml -l e14.example.com,workstation.example.com --ask-vault-pass

# 3. No limit — targets all apps_cacert hosts
ansible-playbook cacert.yml --ask-vault-pass
```

Without the lazy `setup` task, only options 2 and 3 would work. Option 1 is the typical workflow when you only changed a passphrase on the CA manager and want to redistribute bundles without scanning every host.

## Kubernetes TLS Secret Deployment

The role can deploy certificates and their private keys as Kubernetes TLS Secrets (`type: kubernetes.io/tls`) directly via the Kubernetes API. This is opt-in per cert — existing certs are unaffected unless you explicitly set a `k8s_namespace` on them.

### Prerequisites

- The `kubernetes.core` collection must be installed on the Ansible control host.
- Three global variables must be set (typically in `group_vars`):

| Variable | Purpose |
| - | - |
| `cacert_k8s_api_url` | Kubernetes API endpoint in `host:port` format (e.g. `junicluster0.t.libcom.de:6443`). |
| `cacert_k8s_api_token` | Bearer token for authenticating to the Kubernetes API. Vault-encrypt this. |
| `cacert_k8s_ca_b64` | Base64-encoded CA certificate used by the Kubernetes API server for TLS verification. Vault-encrypt this. |

When all three are empty (their defaults), k8s deployment is completely disabled regardless of per-cert `k8s_namespace` settings.

### Opting in per cert

Add `k8s_namespace` to any cert item to deploy it to k8s in addition to (or instead of) the host filesystem:

**Client certs** (`cacert_clientcerts`):
```yaml
cacert_clientcerts:
  - common_name: "jochen"
    dest: "/etc/pki/tls/private"
    state: "present"
    k8s_namespace: "nginx-test"
```
Deploys cert+key as a TLS Secret named `<ca>-client-<common_name>` (e.g. `main_jochenit-client-jochen`) in namespace `nginx-test`. The cert and key are also written to the host filesystem at `dest` as usual.

**Default server cert** (per-host automatic cert):
```yaml
cacert_defaultcert_k8s_namespace: "nginx-test"
```
Deploys the host's default cert+key as a TLS Secret named `<ca>-server-<inventory_hostname>` in the given namespace.

**Additional server certs** (`cacert_additionalcerts`):
```yaml
cacert_additionalcerts:
  - id: "wildcard_lpv4"
    common_name: "*.lpv4.net"
    k8s_namespace: "nginx-test"
```
Deploys the cert+key as a TLS Secret named `<ca>-server-<id>` in the given namespace.

### Behaviour

- The TLS Secret is created or updated via `kubernetes.core.k8s` (declarative — idempotent on re-run).
- The cert and key are slurped from the target host (or CA manager host for k8s-only certs) and uploaded as base64 `tls.crt` / `tls.key` data fields.
- Setting `state: absent` on the cert item also deletes the TLS Secret from the namespace.
- All k8s API calls are made from the Ansible control host (`delegate_to: localhost`) — no k8s client needs to be installed on target hosts.
- The CA cert is decoded from `cacert_k8s_ca_b64` to a temp file on the control host for TLS verification of the API connection.

### Kubernetes-only certificates

Sometimes you need certificates that exist exclusively in Kubernetes — they should never be written to any target host filesystem. Two dedicated lists cover this:

**`cacert_k8s_servercerts`** — server certs generated on the CA manager host, deployed as k8s TLS Secrets only:

```yaml
cacert_k8s_servercerts:
  - id: "nginx-ingress-wildcard"
    common_name: "*.lpv4.net"
    k8s_namespace: "nginx-ingress"
    altnames:
      - name: "*.lpv4.net"
        prefix: "DNS"
```

Schema is identical to `cacert_additionalcerts` except:
- `k8s_namespace` is **mandatory** (there's no host filesystem destination)
- No `dest`, `additionalpaths`, or `key_additionalpaths` — certs never touch a host
- `id` is used as part of the k8s Secret name (`<ca>-server-<id>`)
- Unset fields inherit from `cacert_defaultcert_*` scalars

**`cacert_k8s_clientcerts`** — client certs generated on the CA manager host, deployed as k8s TLS Secrets only:

```yaml
cacert_k8s_clientcerts:
  - common_name: "mqtt-client"
    k8s_namespace: "iot"
```

Schema is identical to `cacert_clientcerts` except:
- `k8s_namespace` is **mandatory**
- No `dest` — cert never touches a host
- No `additionalhosts`, no PKCS#12 bundle generation (not needed for k8s)
- `common_name` is used as part of the k8s Secret name (`<ca>-client-<common_name>`)
- Unset fields inherit from `cacert_clientcert_*` scalars

**Lifecycle**: Both lists support `state: present` (generate + deploy) and `state: absent` (delete the TLS Secret from k8s). The temporary private key on the CA manager host is always removed after use, so k8s-only certs are re-issued on every run. Setting a CA to `state: absent` also deletes all Secrets that CA issued.

**Summary of k8s deployment paths:**

| Feature | Variable | Touches host FS? | Goes to k8s? |
| - | - | - | - |
| Dual-deploy client cert | `cacert_clientcerts[].k8s_namespace` | Yes (at `dest`) | Yes |
| Dual-deploy default server cert | `cacert_defaultcert_k8s_namespace` | Yes (OS paths) | Yes |
| Dual-deploy additional server cert | `cacert_additionalcerts[].k8s_namespace` | Yes (OS paths) | Yes |
| k8s-only server cert | `cacert_k8s_servercerts` | No | Yes |
| k8s-only client cert | `cacert_k8s_clientcerts` | No | Yes |
