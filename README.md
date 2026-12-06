# Static-Site-DevSecOps

A static restaurant website deployed on AWS EKS with a DevSecOps pipeline:
every push to `main` is scanned for code quality and image vulnerabilities,
built, pushed to GHCR, and deployed to Kubernetes by ArgoCD — with
Prometheus monitoring and email alerts on top.


## Goal

Build a small project the way a real team would run it, not just "it works
on my machine":

1. **Reproducible infrastructure** — the VPC and EKS cluster are Terraform
   code, not clicks in the console.
2. **Security before deploy** — SonarQube blocks bad code and Trivy blocks
   vulnerable images. A failing scan means no push and no deploy.
3. **GitOps deployment** — the Git repo is the source of truth. ArgoCD
   syncs the Helm chart from Git, so a change in Git is a change in the
   cluster.
4. **Observable in production** — nginx metrics in Prometheus, a Grafana
   dashboard, and alerts that email me when a pod restarts or is replaced.

## Architecture

![Architecture diagram](docs/architecture.png)


## Flow:

```
Developer --git push main--> GitHub
  --> GitHub Actions CI: SonarQube -> Trivy -> docker build -> push GHCR
  --> CI updates k8s/Helm/my-static-web/values.yaml (image tag = commit SHA)
  --> ArgoCD (automated sync, prune + selfHeal) --> EKS
  --> Ingress nginx -> Service (LoadBalancer :8080) -> nginx pods x2
User --> http://<ELB-hostname>:8080 --> nginx pods

Terraform (once): bootstrap S3 state bucket -> VPC (2 AZs) -> EKS 1.33

Monitoring: nginx stub_status -> nginx-exporter :9113 -> Prometheus
  -> Grafana dashboard -> Alertmanager -> Gmail
```

### Repository structure

```
.
├── .github/workflows/ci.yaml      # CI: SonarQube, Trivy, build/push, update values.yaml
├── ArgoCD/application.yaml       # ArgoCD Applications: static-site + nginx-exporter
├── Monitoring/
│   ├── nginx-exporter-values.yaml    # prometheus-nginx-exporter Helm values
│   ├── prometheus-alert-rules.yaml   # PodRestarted / PodRecreated / PodCrashLooping
│   ├── alertmanager-values(mail).yaml # Alertmanager SMTP (Gmail) config
│   └── grafana-dashboard.json        # Grafana dashboard for nginx metrics
├── bootstrap/main.tf             # S3 state bucket: versioning, encryption, logging, HTTPS-only
├── docker/Dockerfile             # nginx:alpine, non-root appuser, full apk upgrade
├── k8s/
│   ├── kind-config.yaml          # local kind cluster (for testing)
│   └── Helm/my-static-web/       # Helm chart: Deployment, Service, Ingress, ServiceAccount
├── nginx/nginx.conf              # security headers + stub_status (for the exporter)
├── terraform/
│   ├── vpc.tf                    # VPC module, 2 AZs, single NAT gateway
│   ├── eks.tf                    # EKS module, Kubernetes 1.33, 2x t3.medium
│   └── backend.tf                # S3 backend, native lockfile
├── web-page/Restaurant.html      # the static site
└── sonar-project.properties      # SonarQube project config
```

## Tools — and why I chose them

| Tool | Why this one |
| --- | --- |
| **GitHub Actions** | CI lives with the code, no extra server to run. It already integrates with GHCR and can commit the new image tag back to the repo. |
| **SonarQube** | Quality Gate runs before the build. If the code fails the gate, the pipeline stops — the bad code never becomes an image. |
| **Trivy** | Scans the built image and fails the pipeline on `CRITICAL,HIGH` vulnerabilities (`exit-code: 1`, `ignore-unfixed: true`). A vulnerable image is never pushed. |
| **Docker + nginx:alpine** | Small base image, fast builds, and nginx is the right tool for a static site. The image runs nginx as a non-root user (`appuser`) and exposes port 8080. |
| **Terraform (AWS modules)** | `terraform-aws-modules/vpc/aws ~> 6.0` and `terraform-aws-modules/eks/aws ~> 21.0`, modules only — no hand-written VPC/EKS resources. State lives in S3 with versioning, encryption, access logging, an HTTPS-only bucket policy, and native lockfile (`use_lockfile = true`). |
| **AWS EKS, Kubernetes 1.33** | Managed control plane, so I focus on the workload. 2 AZs (`us-east-1a`/`us-east-1b`), 2 nodes, `t3.medium`, AL2023. |
| **Helm** | The app is one chart (`k8s/Helm/my-static-web`): Deployment (2 replicas), Service (`LoadBalancer`, port 8080), Ingress (`nginx`, host `my-static-app.local`). Changing a value is a one-line change, and the CI updates only the image tag. |
| **ArgoCD** | GitOps: ArgoCD watches the chart in Git and syncs it automatically (`prune: true`, `selfHeal: true`). No `kubectl apply` after the first install, and manual changes in the cluster get reverted to Git. |
| **Prometheus (kube-prometheus-stack) + nginx-exporter** | The exporter reads nginx's `stub_status` page and turns it into metrics (`nginx_http_requests_total`, `nginx_connections_active`, `nginx_up`). A `ServiceMonitor` lets the Prometheus Operator discover it automatically — no manual scrape config. |
| **Grafana** | Dashboard for the nginx metrics (requests/second, active connections, up status). Import `Monitoring/grafana-dashboard.json`. |
| **Alertmanager + Gmail** | Email alerts via Gmail SMTP with an App Password. Rules: `PodRestarted`, `PodRecreated`, `PodRestartingTooOften`, `PodCrashLooping`. |
| **kind** | Local Kubernetes for testing the exporter, the dashboard, and the alerts before touching EKS — free, and mistakes there cost nothing. |

## How to run it from scratch

### Prerequisites

- An AWS account with credentials configured (`aws configure`)
- Terraform `>= 1.5.7`, `kubectl`, `helm`, `docker`, `git`
- Optional, for local testing: `kind`

### 1. Create the Terraform state bucket (once)

```bash
cd bootstrap
terraform init
terraform plan
terraform apply
```

This creates the S3 bucket `devops-eks-tfstate-2026` (versioning,
encryption, public-access block, `prevent_destroy = true`) and a separate
log bucket. Do not run a full `terraform destroy` in `bootstrap/` — it is
blocked by `prevent_destroy` on purpose.

### 2. Provision the VPC and EKS cluster

```bash
cd ../terraform
terraform init 
terraform plan
terraform apply
```

This takes about 15–20 minutes. It creates the VPC `10.0.0.0/16`
(private `10.0.1.0/24`, `10.0.2.0/24`; public `10.0.101.0/24`,
`10.0.102.0/24`, single NAT gateway) and the EKS cluster `devops-eks`
(Kubernetes 1.33, 2× `t3.medium` nodes).

```bash
aws eks --region us-east-1 update-kubeconfig --name devops-eks
kubectl get nodes
```

### 3. Install the cluster add-ons

```bash
# Ingress controller
helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx
helm install ingress-nginx ingress-nginx/ingress-nginx \
  -n ingress-nginx --create-namespace \
  --set controller.service.type=LoadBalancer

# ArgoCD
kubectl create namespace argocd
kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
## To get the password of ArgoCD UI 
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo 
```

```
# Prometheus stack (monitoring)
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm install prometheus prometheus-community/kube-prometheus-stack \
  -n monitoring --create-namespace --version 45.7.1
```

> Pin the Prometheus stack to `45.7.1` when upgrading an existing install:
> upgrading straight to the latest chart failed because the new chart needs
> newer CRDs than the cluster has. For a fresh install the latest chart is
> fine; for an upgrade, upgrade the CRDs first or pin the version.

### 4. Deploy the app (two ways — pick ArgoCD)

**GitOps (recommended):**

```bash
kubectl apply -f ArgoCD/application.yaml
kubectl -n argocd get applications
```

ArgoCD creates the `static-site` Application (chart in
`k8s/Helm/my-static-web`, namespace `static-web`) and the `nginx-exporter`
Application (chart `prometheus-nginx-exporter` 2.0.1, values from
`Monitoring/nginx-exporter-values.yaml`, namespace `monitoring`).

**Manual (for a first test):**

```bash
helm install static-web ./k8s/Helm/my-static-web -n static-web --create-namespace
helm install nginx-exporter prometheus-community/prometheus-nginx-exporter \
  -n monitoring -f Monitoring/nginx-exporter-values.yaml
```

### 5. Open the site

```bash
kubectl -n static-web get svc static-site-app
```

Open the hostname from the `EXTERNAL-IP` column with port 8080:

```
http://<ELB-hostname>:8080
```

Use `http://`, not `https://` — there is no TLS certificate yet, so
`https` gives `ERR_SSL_PROTOCOL_ERROR`. The Ingress host
`my-static-app.local` only works if you add that hostname to your DNS /
hosts file pointing at the ingress LoadBalancer; the Service URL above
works without any domain.

### 6. Check monitoring and alerts

```bash
# Exporter metrics (should show nginx_up 1)
kubectl -n monitoring port-forward svc/nginx-exporter 9113:9113
curl -s localhost:9113/metrics | grep nginx_

# Prometheus
kubectl -n monitoring port-forward svc/prometheus-kube-prometheus-prometheus 9090:9090
# open localhost:9090, query: nginx_http_requests_total

# Grafana (admin / prom-operator)
kubectl -n monitoring port-forward svc/prometheus-grafana 3000:3000
# Dashboards -> Import -> Monitoring/grafana-dashboard.json

# Alertmanager
kubectl -n monitoring port-forward svc/prometheus-kube-prometheus-alertmanager 9093:9093
# open localhost:9093
```

Apply the alert rules and the email config:

```bash
kubectl apply -f Monitoring/prometheus-alert-rules.yaml
# Edit Monitoring/alertmanager-values(mail).yaml first:
# put your Gmail address in smtp_from / smtp_auth_username / to,
# and a Gmail App Password (16 characters, no spaces) in smtp_auth_password.
# Never commit a real password, and never paste one in chat.
helm upgrade prometheus prometheus-community/kube-prometheus-stack \
  -n monitoring --version 45.7.1 \
  -f "Monitoring/alertmanager-values(mail).yaml"
```

Test an alert with a rollout restart — `PodRecreated` should fire:

```bash
kubectl -n static-web rollout restart deploy/static-site-app
```

### 7. Tear it down (stop the bill)

```bash
cd terraform
terraform destroy
```

If `destroy` fails with `DependencyViolation` on the subnets / IGW, a
Kubernetes-created LoadBalancer is still holding ENIs in the VPC — delete
that LoadBalancer first (see Challenges, #3), then run `destroy` again.

## Challenges I Faced

### 1. Trivy kept failing the pipeline — the fix was to upgrade *everything*, not just the named packages

**Problem.** The CI pipeline failed on the Trivy scan. The first scan
found 8 `HIGH` vulnerabilities on Alpine 3.24.4 — OpenSSL
(`libcrypto3`/`libssl3`) and 6 `libxml2` CVEs. I fixed those by name in the
Dockerfile (`apk upgrade libcrypto3 libssl3 libxml2`), and the next scan
still failed with 3 `HIGH` — the same CVE counted three times in
`busybox` / `busybox-binsh` / `ssl_client` (CVE-2026-140044).

**Root cause.** Upgrading packages by name only fixes the CVEs I already
know about. The next vulnerable package in the image stays old, so the
scan fails again on a different CVE.

**Fix.** Replace the named upgrade with a full upgrade in
`docker/Dockerfile`:

```dockerfile
RUN apk update && apk upgrade --no-cache
```

**Result.** The next pipeline run (#24) was green, the image was pushed to
GHCR, and the `values.yaml` tag updated. **What I learned:** in a scan
gate, patch the whole image — allowlisting packages by name just moves the
failure to the next package.

### 2. EKS rejected a single-AZ VPC — the cluster needs at least two AZs

**Problem.** My first design used one AZ (`us-east-1a`) to keep things
simple. `terraform apply` failed with:

```
InvalidParameterException: Subnets specified must be in at least two
different AZs
```

**Root cause.** The EKS control plane requires subnets in at least two
Availability Zones. That is not a Terraform limitation — it is an EKS
requirement, and no single-AZ configuration can work around it.

**Fix.** Changed `terraform/vpc.tf` to two AZs (`us-east-1a`,
`us-east-1b`), with two private subnets (`10.0.1.0/24`, `10.0.2.0/24`)
and two public subnets (`10.0.101.0/24`, `10.0.102.0/24`), and set
`control_plane_subnet_ids = module.vpc.private_subnets` in `eks.tf`.
Subnets are free, so the fix cost nothing.

**Result.** `apply` succeeded. **What I learned:** read the managed
service's constraints before designing the network around it — a "simpler"
design that the platform rejects is not simpler.

### 3. `terraform destroy` was blocked by a LoadBalancer Terraform never created

**Problem.** `terraform destroy` failed with `DependencyViolation`: the two
public subnets and the Internet Gateway could not be deleted because they
still had dependencies, and the state lock was released with the resources
still in AWS — still billing.

**Root cause.** Kubernetes had created a LoadBalancer (Service type
`LoadBalancer`) outside Terraform. That LoadBalancer owned two ENIs in the
public subnets. Terraform cannot delete resources it does not manage, so
it could not delete the subnets or detach the IGW while those ENIs existed.

**Fix.** Delete the LoadBalancer itself first (AWS console → EC2 →
Load Balancers, or `aws elb delete-load-balancer`), wait 2–3 minutes for
its ENIs to disappear, then run `terraform destroy` again. After that the
state showed only the VPC, IGW, and public subnets left, and a retry
clears them.

**Result.** The destroy completed and the billing stopped.
**What I learned:** a Kubernetes `LoadBalancer` Service is real AWS
infrastructure, not just a Kubernetes object. Anything the cluster creates
outside Terraform has to be deleted outside Terraform first, or the
destroy will fail on resources that look unrelated.

## Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| `nginx_up 0`, exporter logs `404` on `/stub_status` | `stub_status` is not in the running nginx image | Add the `stub_status` location to `nginx/nginx.conf`, rebuild, and restart the pods |
| `nginx_up 0`, exporter logs `no such host` | Wrong Service name / namespace in `nginxServer` | Check `kubectl get svc -A`, fix the URL in `Monitoring/nginx-exporter-values.yaml` |
| `404 Not Found` from nginx on the ELB URL | You opened the Ingress LoadBalancer, whose only host is `my-static-app.local` | Open the **Service** LoadBalancer URL with `:8080`, or add the host to your DNS/hosts file |
| `ERR_SSL_PROTOCOL_ERROR` | You opened `https://` — there is no TLS certificate | Open `http://<ELB-hostname>:8080` |
| ArgoCD sync fails: host/path already defined in ingress | The site was installed both manually (`helm install`) and by ArgoCD | Uninstall the manual release (`helm uninstall static-web -n static-web`), let ArgoCD own it |
| ArgoCD: `no matches for kind "Application"` | ArgoCD (or its CRDs) is not installed | Re-apply the ArgoCD install manifest; if a CRD apply fails with "annotation too long", use `kubectl create` / `--server-side` |
| Helm upgrade of kube-prometheus-stack fails on CRD fields | New chart version needs newer CRDs | Pin `--version 45.7.1` or upgrade the CRDs first |
| `PodRestarted` does not fire after a rollout | A rollout creates a **new** pod (restarts = 0); the restart counter only counts restarts inside the same pod | Use the `PodRecreated` rule (`time() - kube_pod_created < 300`); test a restart rule with `pkill nginx` inside the pod instead |
