#!/usr/bin/env bash
# Jednorazowa konfiguracja CI: konto pipeline'u, bucket na state, OIDC (Workload
# Identity Federation) i 4 sekrety w GitHubie. Można uruchamiać wielokrotnie.
#
# Użycie (w katalogu sklonowanego własnego forka):
#   gcloud auth login
#   gh auth login
#   ./scripts/setup_oidc.sh <project_id>

set -euo pipefail

PROJECT_ID="${1:?Podaj project_id}"
REGION="europe-central2"
BUCKET="${PROJECT_ID}-tfstate"
SA_NAME="github-terraform"
SA="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
POOL="github-pool"
PROVIDER="github-provider"

# Każde polecenie gcloud działa na tym projekcie, niezależnie od `gcloud config`
export CLOUDSDK_CORE_PROJECT="$PROJECT_ID"

# Świeżo utworzone konto bywa przez chwilę niewidoczne dla IAM
retry() {
  local i
  for i in 1 2 3 4 5; do
    "$@" >/dev/null && return 0
    echo "    próba ${i}/5 nieudana, czekam 10 s..."
    sleep 10
  done
  echo "Nie udało się: $*" >&2
  return 1
}

# ─── Sprawdzenie przed zmianami ──────────────────────────────────────────────
# Repo bierzemy z origin: w forku samo `gh repo view` może wskazać repo źródłowe.
ORIGIN="$(git remote get-url origin)"
REPO="$(gh repo view "$ORIGIN" --json nameWithOwner --jq .nameWithOwner)"
PERMISSION="$(gh repo view "$ORIGIN" --json viewerPermission --jq .viewerPermission)"
if [ "$PERMISSION" != "ADMIN" ]; then
  echo "Nie jesteś administratorem ${REPO}. Zrób fork i uruchom skrypt w jego klonie." >&2
  exit 1
fi
gcloud projects describe "$PROJECT_ID" >/dev/null

echo "Projekt GCP: ${PROJECT_ID}"
echo "Repo GitHub: ${REPO} (sekrety CI zostaną ustawione lub nadpisane)"
read -r -p "Kontynuować? [t/N] " answer
case "$answer" in
  t | T | tak) ;;
  *) echo "Przerwano."; exit 1 ;;
esac

# ─── GCP: API, konto, bucket ─────────────────────────────────────────────────
echo "==> Włączanie API"
gcloud services enable \
  cloudresourcemanager.googleapis.com \
  iam.googleapis.com \
  iamcredentials.googleapis.com \
  serviceusage.googleapis.com \
  storage.googleapis.com \
  sts.googleapis.com

echo "==> Konto pipeline'u: ${SA}"
if ! gcloud iam service-accounts describe "$SA" >/dev/null 2>&1; then
  gcloud iam service-accounts create "$SA_NAME" --display-name="GitHub Actions Terraform"
fi

# editor nie pozwala nadawać ról, a Terraform robi to na projekcie, bucketach
# i Cloud Run. Taki zestaw daje w praktyce pełnię praw: tylko projekt szkoleniowy.
for role in \
  roles/editor \
  roles/resourcemanager.projectIamAdmin \
  roles/run.admin \
  roles/storage.admin; do
  echo "    ${role}"
  retry gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:${SA}" --role="$role" --condition=None
done

echo "==> Bucket na state: gs://${BUCKET}"
if ! gcloud storage buckets describe "gs://${BUCKET}" >/dev/null 2>&1; then
  gcloud storage buckets create "gs://${BUCKET}" \
    --location="$REGION" --uniform-bucket-level-access
fi
gcloud storage buckets update "gs://${BUCKET}" --versioning

# ─── OIDC: pula, provider, powiązanie repo z kontem ──────────────────────────
echo "==> OIDC dla ${REPO}"
if ! gcloud iam workload-identity-pools describe "$POOL" --location=global >/dev/null 2>&1; then
  gcloud iam workload-identity-pools create "$POOL" --location=global
fi

# Warunek wpuszcza tylko tokeny z tego jednego repo
action="create-oidc"
if gcloud iam workload-identity-pools providers describe "$PROVIDER" \
  --location=global --workload-identity-pool="$POOL" >/dev/null 2>&1; then
  action="update-oidc"
fi
gcloud iam workload-identity-pools providers "$action" "$PROVIDER" \
  --location=global --workload-identity-pool="$POOL" \
  --issuer-uri="https://token.actions.githubusercontent.com" \
  --attribute-mapping="google.subject=assertion.sub,attribute.repository=assertion.repository" \
  --attribute-condition="assertion.repository=='${REPO}'"

# Pełna ścieżka zawiera już numer projektu: projects/<NUMER>/locations/global/...
POOL_PATH="$(gcloud iam workload-identity-pools describe "$POOL" \
  --location=global --format='value(name)')"
retry gcloud iam service-accounts add-iam-policy-binding "$SA" \
  --role=roles/iam.workloadIdentityUser \
  --member="principalSet://iam.googleapis.com/${POOL_PATH}/attribute.repository/${REPO}"

# ─── Sekrety w GitHubie ──────────────────────────────────────────────────────
echo "==> Sekrety w ${REPO}"
gh secret set GCP_PROJECT_ID --repo "$REPO" --body "$PROJECT_ID"
gh secret set TF_STATE_BUCKET --repo "$REPO" --body "$BUCKET"
gh secret set WIF_SERVICE_ACCOUNT --repo "$REPO" --body "$SA"
gh secret set WIF_PROVIDER --repo "$REPO" --body "${POOL_PATH}/providers/${PROVIDER}"

echo "==> Gotowe. Uruchom workflow: https://github.com/${REPO}/actions"
