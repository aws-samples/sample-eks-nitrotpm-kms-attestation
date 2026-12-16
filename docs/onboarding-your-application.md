# Onboarding your application: run your service on a NitroTPM node and read a secret

This guide applies to the lp layer of this sample (phase 2: the Attestable node image with the `key-broker` baked in). Precondition: `lp/10-deploy.sh` has finished and the `smoke` step passed (the node group `<PREFIX>-p2-prod` has one Ready node). The text uses the default prefix `nitrotpmpoc`; if you changed the prefix, replace it. Evidence tags: **[measured]** observed in a test run, **[public docs]** from AWS or upstream documentation, **[inferred]** reasoning that was not tested.

## First: the application does not touch the TPM

The TPM device and the KMS permissions exist only on the node and are used only by the system service `key-broker` on the node. The key-broker is already part of the node image; **there is nothing to deploy for it**.

Your application pod:
- **does not mount the TPM device**: the quota of the namespace `kbdemo` forbids pods to request the TPM device;
- **needs no IAM permission**;
- does only two things:
  1. its image is signed by digest, and the signature states which application it belongs to (`app`);
  2. at run time it asks the key-broker for the secret through a Unix socket on the node.

When the key-broker receives a request it:
1. identifies which container sent the request and which image it runs;
2. verifies the signature of this image and takes the `app` from it;
3. asks KMS to decrypt, with `app` as the encryption context. KMS also checks the TPM attestation (PCRs) of the node.

So the plaintext is returned only when all three hold: the image is signed, the `app` matches, and the node was not tampered with.

## How the data is encrypted and decrypted

Business data (for example a database password) is plaintext at only two moments: **on the ops machine before you seal it**, and **after the key-broker has handed it to your process**. Everything stored or transported in between is ciphertext.

```mermaid
---
title: Sealing and unsealing of business data
---
sequenceDiagram
    participant Ops as ops machine
    participant KMS as KMS
    participant SM as Secrets Manager
    participant KB as key-broker
    participant App as application container
    Ops->>KMS: Encrypt(plaintext, app=trade-svc)
    KMS-->>Ops: ciphertext (bound to app)
    Ops->>SM: write the ciphertext only
    App->>KB: ask for datasource.password
    KB->>KB: verify the signature, get app
    KB->>SM: get the ciphertext
    KB->>KMS: Decrypt(ciphertext, app, TPM attestation)
    KMS->>KMS: check role, PCRs, app
    KMS-->>KB: a result that only this node can open
    KB->>KB: open with the temporary private key
    KB-->>App: 200 + plaintext
```

### Encryption: which key, and where it shows

| Stage | Where | Description |
|---|---|---|
| Which key encrypts | `ci/seal-secret.sh`: `aws kms encrypt --key-id <release key> --encryption-context app=<app>` | The release key is the **symmetric** KMS key that was created at deployment, alias `alias/nitrotpmpoc-p2-release`; its ARN is in `.state/state.env` as `P2_RELEASE_KEY_ARN` |
| Which application the ciphertext is bound to | Encryption context `app=<app>` | At decryption exactly the same context must be given, otherwise KMS refuses (`InvalidCiphertextException`) |
| Where it is stored | Secrets Manager `nitrotpmpoc/p2-<name>`, binary | Ciphertext only; someone who can read this secret cannot open it |
| Who can encrypt | The statement `AllowEncryptByKeyAdmin` in the key policy of the release key | Granted to the ops role that deployed it. The key policy also gives the account root `kms:*`, so an identity in the account that has `kms:Encrypt` through IAM can encrypt too; tighten this for production, see "Security and hardening" 2.3 ([security-and-hardening.md](security-and-hardening.md)) |

### Decryption: why only a signed image gets the secret

| Stage | Where | Description |
|---|---|---|
| Take out `app` | key-broker `server.py`: identify the container that sent the request, then the image digest, verify the cosign signature, take `app` from the signature | `app` comes from the signature and is **not a request parameter**; the application container cannot change it |
| Decrypt with `app` | key-broker `release.py`: `kms.decrypt(..., EncryptionContext={"app": app}, Recipient=<TPM attestation>)` | An image whose signature says `web` that asks for a `trade-svc` ciphertext has the wrong context, and KMS refuses |
| The checks of KMS | Key policy of the release key: `DenyDecryptWithoutApprovedPCR4/12/13`, `DenyDecryptWithoutAppContext`, `DenyDecryptExceptNodeRole` | If the node image was changed (PCRs differ), the caller is not the role of the TPM node group, or the app context is missing, KMS refuses at once |
| The plaintext is not in the KMS response | KMS returns `CiphertextForRecipient` | Only the private key for the temporary public key in the TPM attestation can open it; that private key exists only in the memory of the key-broker and is dropped after use |

### How to seal your own data

In one sentence: seal on the ops machine with the script. **Do not call KMS yourself and write to Secrets Manager by hand**: if the context, the name prefix or the binary format is wrong in one place, the key-broker cannot open it.

```bash
# Recommended: one command, the password is typed twice (not echoed)
lp/biz/onboard.sh --app trade-svc --tag <tag> --secret datasource.password

# Or call the lower-level script (plaintext in a file with mode 600, deleted afterwards)
SEAL_KEY_ARN=$(sed -n 's/^P2_RELEASE_KEY_ARN=//p' .state/state.env) \
  ci/seal-secret.sh p2-datasource.password trade-svc ./pw.txt && shred -u ./pw.txt
```

One ciphertext can hold at most 4 KB (the plaintext limit of KMS `Encrypt` is 4096 bytes [public docs]). For larger data such as certificates or configuration files, encrypt the file with a data key (AES) first, and then use the method above to encrypt only this data key.

### Could an asymmetric key be used instead, with encryption by public key?

Technically KMS supports RSA asymmetric encryption keys: the public key can be downloaded, **anyone can encrypt offline without AWS permissions**, and only the private key (inside KMS) can decrypt. In this sample we **do not recommend switching**, for three reasons:

1. **Isolation by application would be lost** [public docs: the KMS documentation says an encryption context is supported only for symmetric keys]. Today `app=<app>` makes sure that web cannot read the secret of trade-svc. With RSA there is no context, so you would need one RSA key per application and would have to change the key-broker to select the key by app, which is not a small change.
2. **Anyone can create ciphertext.** The public key is public, so anyone can encrypt a "fake database password". As long as that person can write to Secrets Manager, your application can be led to a database that the attacker controls. With the symmetric release key, only an identity that is granted `kms:Encrypt` can create valid ciphertext; once you narrow it to one encryption role for production (see "Security and hardening" 2.3), the ciphertext itself tells who put it there.
3. **Less data per item** [public docs: with RSAES_OAEP_SHA_256, RSA_4096 allows at most 446 bytes and RSA_2048 at most 190 bytes]; larger data needs envelope encryption anyway.

Also, KMS decryption of an RSA ciphertext with a NitroTPM attestation (`Recipient`) and PCR conditions was **not tested** [inferred], so verify it before you switch.

**When public-key encryption is worth considering**: the party that encrypts the data is not in your AWS account, or is fully offline (for example another security team or an HSM environment that produces passwords and must not get KMS permissions). A simpler approach then is that this party hands the data to the ops machine, which seals it the way it is done today; or evaluate "one RSA key per application" separately.

## Automation script: `lp/biz/onboard.sh` (since v0.6)

Steps 1, 2, 3 and 5 of the "manual flow" below, and one read check, are done by this script in one command. It only calls the existing `ci/sign.sh`, `ci/seal-secret.sh` and kubectl, and it creates nothing except the signature, the secrets and one temporary check pod.

### Usage

After your CI has pushed the image to the ECR repository `nitrotpmpoc-demo`, run this on the **ops machine, in the repository root**:

```bash
lp/biz/onboard.sh --app trade-svc --tag trade-svc-1.0.0 \
    --secret datasource.password --secret redis.password --check
kubectl apply -f trade-svc.yaml    # first add the start command, environment variables and resources in the file
```

| Option | Meaning |
|---|---|
| `--app <app>` | Application name, written into the signature; the secret is also bound to this app. Lowercase letters, digits, `-`, at most 63 |
| `--tag <tag>` or `--digest sha256:...` | The image. With a tag the script resolves the digest and uses only the digest afterwards |
| `--repo <name>` | ECR repository, default `nitrotpmpoc-demo` |
| `--secret <name>` | The name your application uses to read the secret (without `p2-`); it can be given several times. The value is typed twice on the terminal, not echoed |
| `--secret <name>=<file>` | The value is read from a file (for calls from CI or scripts; without a terminal you must use this) |
| `--reseal` | Seal secrets that exist already again (use it to change a password) |
| `--yaml <file>` | Where the generated Deployment is written, default `./<app>.yaml` |
| `--namespace <ns>` | Default `kbdemo` |
| `--check` | Starts a temporary pod `<app>-kbcheck` from this image, reads each secret through the key-broker, prints only the status code, the length and the sha256 (a secret sealed in this run is compared with the input value), and deletes the pod. The image needs `sh`, and `curl` or `python3` |

### What it does, and what a second run does

| Step | What it does | On a second run |
|---|---|---|
| 1/4 image | Resolves the digest of the tag and checks that the image is in ECR | - |
| 2/4 signature | Signs by digest with `app=<app>` and verifies with the same public key `broker/cosign.pub` that is on the node | Already signed with the same app: skipped; already signed as another app: stops (an image belongs to one app only) |
| 3/4 secrets | Encrypts every `--secret` with the release key (context `app=<app>`) and writes it to `nitrotpmpoc/p2-<name>`; the temporary plaintext file is deleted after use | Exists already: skipped (`--reseal` overwrites it) |
| 4/4 YAML | Writes the Deployment: node selection, toleration, read-only mount of the socket, image by digest | Writes the same content again |
| `--check` | A temporary pod reads each secret once | - |

The last lines of a normal output:

```
[12:31:00] CHECK datasource.password: 200, 32 0429e5905d1b...
[12:31:02] CHECK redis.password: 200, 32 4bc13efd08a8...
[12:31:02] check passed: the signed image app=trade-svc reads every secret through the key-broker on the NitroTPM node
```

### When the script stops on purpose

| Situation | Message of the script |
|---|---|
| The tag does not exist | `image nitrotpmpoc-demo:<tag> not found ... (push it first)` |
| The same image is already signed as another app | `the image is already signed with app=...; one image belongs to one app` |
| A secret name has `p2-` in it | `give the name the app reads (without 'p2-')` |
| No terminal and no `=<file>` | `no terminal to ask for the value; use --secret <name>=<file>` |
| `--check` reads something other than 200 | Prints the status code and the reason (`unsigned`, `kms-denied` and so on; compare with "Common errors" below) |

Measured in the test run: the first run signed and sealed 2 secrets, `--check` read a 200 and the sha256 equals the input value; the same command a second time skipped everything; each stop case in the table was triggered; interactive input on a terminal worked and the temporary plaintext file was deleted; after deploying the generated YAML the application container read a 200; an unsigned image got a 403 `unsigned`, and an image of another app got a 403 `kms-denied` [measured]. The `python3` branch of `--check` was not tested (the test image had `curl`).

How to read in code is in step 4 below. If something goes wrong, check it against the manual flow below, step by step.

## Manual flow (6 steps)

| Step | Where | What |
|---|---|---|
| 1 | Your CI / build host | Build the application image and push it to the ECR repository `nitrotpmpoc-demo`; note the digest |
| 2 | Ops machine, repository root | `ci/sign.sh` signs by digest and sets `app` |
| 3 | Ops machine, repository root | `ci/seal-secret.sh` seals the business data and writes it to Secrets Manager |
| 4 | Application code | Read the secret from `/kb/broker.sock` at start-up |
| 5 | Ops machine | Deploy to `kbdemo` with the pod template below |
| 6 | Ops machine | Verify: the signed image gets a 200, every other case must fail |

The example is a Java service named `trade-svc` that reads the database password `datasource.password`. Replace every `trade-svc` with your own application name.

---

### Step 1: push the image, get the digest

Use your own CI or a build host (the ops machine has no docker):

```bash
ECR=<ACCOUNT>.dkr.ecr.<REGION>.amazonaws.com
aws ecr get-login-password | docker login --username AWS --password-stdin $ECR
docker build -t $ECR/nitrotpmpoc-demo:trade-svc-1.0.0 .
docker push $ECR/nitrotpmpoc-demo:trade-svc-1.0.0
```

Then get the digest on the ops machine:

```bash
aws ecr describe-images --repository-name nitrotpmpoc-demo --image-ids imageTag=trade-svc-1.0.0 --query 'imageDetails[0].imageDigest' --output text
```

Notes:
- **Use the repository `nitrotpmpoc-demo`**: the signing permission of ops covers only this repository. For a separate application repository, its name must start with `nitrotpmpoc-`, and the administrator must widen the Resource of the statement `EcrDemoImages` in the ops policy to the new repository.
- **A tag cannot be reused**: tags in this repository are immutable; use a new tag for every build.
- **The image must be able to reach a Unix socket**: the simplest way is to install `curl`, or connect directly in code (see step 4).

### Step 2: sign (ops machine)

```bash
ci/sign.sh $ECR/nitrotpmpoc-demo@sha256:<digest> trade-svc
```

- You must sign with a reference by `@sha256:`; a tag is refused.
- `app` (here `trade-svc`) may contain only lowercase letters, digits and `-`, at most 63 characters. It decides which secrets this image can open.
- The private key is in KMS and never leaves KMS. Only the role of the ops machine can sign.
- **For later versions**: push the new image and sign the new digest once. You do not need to rebuild the node AMI and you do not need to seal the secrets again (as long as `app` is unchanged).

Check the signature:

```bash
export DOCKER_CONFIG=$(mktemp -d)
printf '{"auths":{"%s":{"auth":"%s"}}}\n' "$ECR" "$(printf 'AWS:%s' "$(aws ecr get-login-password)" | base64 | tr -d '\n')" > "$DOCKER_CONFIG/config.json"
cosign verify --key broker/cosign.pub --insecure-ignore-tlog=true $ECR/nitrotpmpoc-demo@sha256:<digest> | jq -r '.[0].optional.app'   # must print trade-svc
rm -rf "$DOCKER_CONFIG"; unset DOCKER_CONFIG
```

### Step 3: seal the business data (ops machine)

```bash
( umask 077; read -rs -p 'database password (not echoed): ' PW; echo; printf '%s' "$PW" > .state/pw.txt; unset PW )
SEAL_KEY_ARN=$(sed -n 's/^P2_RELEASE_KEY_ARN=//p' .state/state.env) \
  ci/seal-secret.sh p2-datasource.password trade-svc .state/pw.txt
shred -u .state/pw.txt
```

- First argument `p2-datasource.password`: the name in Secrets Manager is `nitrotpmpoc/p2-datasource.password`, and it holds KMS ciphertext, not plaintext. The name that you use to read it is without `p2-`, that is `datasource.password`.
- Second argument `trade-svc`: **it must equal the `app` of the signature in step 2**, otherwise KMS refuses the decryption (`kms-denied`).
- It uses the release key that was created at deployment, which only a node that passed the PCR check can use to decrypt.
- To change the password, run it again with the same name.
- If a service has several secrets, run it once for each, with different names, for example `p2-redis.password` and `p2-api.key`.

### Step 4: read the secret in the application code

The request is `GET http://localhost/v1/secrets/<name>` over the Unix socket `/kb/broker.sock`. On 200 the body is the plaintext.

Shell (for debugging):

```bash
curl -s --unix-socket /kb/broker.sock http://localhost/v1/secrets/datasource.password
```

Java (JDK 16 or newer, standard library only):

```java
import java.io.ByteArrayOutputStream;
import java.net.StandardProtocolFamily;
import java.net.UnixDomainSocketAddress;
import java.nio.ByteBuffer;
import java.nio.channels.SocketChannel;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;

public final class KeyBroker {
    public static byte[] get(String name) throws Exception {
        try (SocketChannel ch = SocketChannel.open(StandardProtocolFamily.UNIX)) {
            ch.connect(UnixDomainSocketAddress.of("/kb/broker.sock"));
            String req = "GET /v1/secrets/" + name + " HTTP/1.0\r\nHost: localhost\r\n\r\n";
            ch.write(ByteBuffer.wrap(req.getBytes(StandardCharsets.US_ASCII)));
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            ByteBuffer buf = ByteBuffer.allocate(8192);
            while (ch.read(buf) != -1) { out.write(buf.array(), 0, buf.position()); buf.clear(); }
            byte[] all = out.toByteArray();
            int sep = -1;
            for (int i = 0; i + 3 < all.length; i++)
                if (all[i] == '\r' && all[i + 1] == '\n' && all[i + 2] == '\r' && all[i + 3] == '\n') { sep = i; break; }
            if (sep < 12) throw new IllegalStateException("bad response from key-broker");
            int status = Integer.parseInt(new String(all, 9, 3, StandardCharsets.US_ASCII));   // "HTTP/1.0 200 OK"
            byte[] body = Arrays.copyOfRange(all, sep + 4, all.length);
            if (status != 200)
                throw new IllegalStateException("key-broker " + status + ": " + new String(body, StandardCharsets.UTF_8));
            return body;
        }
    }
}
```

Use: `String pw = new String(KeyBroker.get("datasource.password"), StandardCharsets.UTF_8);`, once at start-up. In Spring Boot you can fetch it before the DataSource is built and set it as `spring.datasource.password`.

> The Java code was written against the HTTP/1.0 interface of the key-broker and was not tested on a node [inferred]. A Python and a Go version are in the README of the repository root ("Read a secret from your application"); the use is the same.

Recommendations:
- One request takes about 1 second. **Read once at start-up and keep the value only in memory.** Do not write it to disk, do not write it to a log, do not put it in an environment variable, and do not read it for every request.
- **The request must come from the container of the signed image**: the key-broker identifies the container by the requesting process. A request from a sidecar in the same pod is judged by the image of the sidecar.

### Step 5: deploy the pod

```yaml
apiVersion: v1
kind: Pod                       # a Deployment is the same, the template.spec part is identical
metadata: {name: trade-svc, namespace: kbdemo, labels: {project: nitrotpmpoc, app: trade-svc}}
spec:
  nodeSelector: {nitrotpm: "true", eks.amazonaws.com/nodegroup: nitrotpmpoc-p2-prod}
  tolerations: [{key: nitrotpm, operator: Equal, value: "true", effect: NoSchedule}]
  containers:
  - name: app
    image: <ACCOUNT>.dkr.ecr.<REGION>.amazonaws.com/nitrotpmpoc-demo@sha256:<digest>   # must be the digest that was signed in step 2
    volumeMounts:
    - {name: kb, mountPath: /kb, readOnly: true}
  volumes:
  - {name: kb, hostPath: {path: /run/key-broker/sock, type: Directory}}
```

```bash
kubectl apply -f trade-svc.yaml
kubectl -n kbdemo wait --for=condition=Ready pod/trade-svc --timeout=300s
```

- You need both `nodeSelector` and `tolerations`: the TPM node has a taint, so without the toleration the pod cannot be scheduled there, and without the nodeSelector it would land on an ordinary node.
- Only the socket directory is mounted, and read-only.
- **Use the namespace `kbdemo` first**; it already has the label and the TPM quota. To use your own namespace, give it the same label (`key-broker-client: "true"`) and ResourceQuota as in `k8s/guardrails.yaml`.
- **The data disk of the node is wiped at every restart**: at every boot it is encrypted with a random key and formatted again. Data in an emptyDir or in local node directories is lost after a restart, and images are pulled again. Put data that must persist on an EBS PV, in S3 or in a database.

### Step 6: verify (the positive case works, the negative cases must fail)

```bash
kubectl -n kbdemo exec trade-svc -- curl -s -w ' %{http_code}\n' --unix-socket /kb/broker.sock http://localhost/v1/secrets/datasource.password | tail -c 4   # only the status code; it should be 200
```

To avoid showing the plaintext on the terminal, the command above shows only the status code. To compare the content, compute the sha256 of the plaintext in the pod and compare it with the value you computed before sealing.

Negative checks (use the demo images that the deployment brings; the image references are in `.state/state.env`):

```bash
. .state/state.env
PREFIX=nitrotpmpoc NODEGROUP=nitrotpmpoc-p2-prod k8s/client-pod.sh neg-unsigned "$DEMO_UNSIGNED" | kubectl apply -f -
PREFIX=nitrotpmpoc NODEGROUP=nitrotpmpoc-p2-prod k8s/client-pod.sh neg-web "$DEMO_WEB" | kubectl apply -f -
kubectl -n kbdemo wait --for=condition=Ready pod/neg-unsigned pod/neg-web --timeout=300s
for p in neg-unsigned neg-web; do kubectl -n kbdemo exec $p -- curl -s --unix-socket /kb/broker.sock http://localhost/v1/secrets/datasource.password; echo; done
kubectl -n kbdemo delete pod neg-unsigned neg-web
```

Expected:
- Unsigned image: `403 {"reason": "unsigned", ...}`
- Signed image of another app (web): `403 {"reason": "kms-denied", ...}`

---

## Common errors

| Symptom | Cause | What to do |
|---|---|---|
| `curl: (7)`, cannot connect to the socket | `/run/key-broker/sock` is not mounted, or the pod is not on a TPM node | Check volumes and nodeSelector against step 5 |
| The pod stays Pending | The toleration is missing, or the TPM node has no free resources | `kubectl -n kbdemo describe pod <name>` shows the reason |
| `404 unknown-secret` | The name is wrong, or the secret was not sealed yet | The name for reading is without `p2-`; confirm with `aws secretsmanager describe-secret --secret-id nitrotpmpoc/p2-<name>` that it exists |
| `403 unsigned` | The digest that the pod uses is not signed, or the image is referenced by tag | Run step 2 for this digest; write the image in the pod as `@sha256:` |
| `403 kms-denied` | The app given when sealing differs from the `app` of the signature, or the node did not pass the PCR check | Compare the two app names first; then look at the `verify-pcr` step of `lp/10-deploy.sh` |
| `403 unknown-caller` | The key-broker cannot identify the container that sent the request | Retry; make sure the request is sent from the application container |

The complete table of errors is in `lp/README-lp.md` 3.6.

## What to do after a change

| Change | What to do |
|---|---|
| A new version (code changed, `app` unchanged) | Push a new image, sign it, update the digest in the pod. No need to seal again, no need to rebuild the AMI |
| Change a password | Run step 3 again with the same name, then restart the pod so that it reads it again |
| Add a service | Sign with a new `app` name and seal its secrets separately. Different apps cannot read each other's secrets |
| Upgrade the key-broker or change the signing key | The node AMI must be rebuilt (run `lp/10-deploy.sh`), and after a change of the signing key all images must be signed again |

## Security and hardening

How signatures are stored and how applications are told apart, replay protection, performance and queueing, who seals in production, and the items to harden before go-live (who can run signed images, who can approve a new PCR4, who can write ciphertext, how the application protects the plaintext, audit and alerting) are in [security-and-hardening.md](security-and-hardening.md). **Before you go to production, have your security team go through the checklist of that document.**
