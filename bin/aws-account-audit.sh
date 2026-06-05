#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  ./aws-account-audit.sh [options]

Options:
  --profile <name>          AWS CLI profile. Optional.
  --region <region>         AWS region for regional calls. Default: us-east-1.
  --output-dir <path>       Output directory. Default: ./out/aws-account-audit
  --days <n>                Lookback days for daily cost report. Default: 30.
  --skip-cost               Skip Cost Explorer calls.
  --skip-freetier           Skip Free Tier API calls.
  --skip-org                Skip AWS Organizations calls.
  --debug                   Print extra debug information.
  -h, --help                Show help.

Examples:
  ./aws-account-audit.sh

  ./aws-account-audit.sh --profile default

  ./aws-account-audit.sh \
    --profile my-profile \
    --region us-east-1 \
    --days 30
EOF
}

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >&2
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "Missing command: $1"
}

run_aws_json() {
  local outfile="$1"
  shift

  set +e
  "${AWS_CMD[@]}" "$@" --output json > "$outfile" 2>"$outfile.err"
  local rc=$?
  set -e

  if [[ "$rc" -ne 0 ]]; then
    echo "{}" > "$outfile"
    return "$rc"
  fi

  return 0
}

json_get() {
  local file="$1"
  local query="$2"
  jq -r "$query // empty" "$file" 2>/dev/null || true
}

iso_now_date() {
  date -u '+%Y-%m-%d'
}

month_start() {
  date -u '+%Y-%m-01'
}

date_days_ago() {
  local days="$1"
  if date -u -d "$days days ago" '+%Y-%m-%d' >/dev/null 2>&1; then
    date -u -d "$days days ago" '+%Y-%m-%d'
  else
    # macOS fallback
    date -u -v-"${days}"d '+%Y-%m-%d'
  fi
}

date_plus_one() {
  local d="$1"
  if date -u -d "$d +1 day" '+%Y-%m-%d' >/dev/null 2>&1; then
    date -u -d "$d +1 day" '+%Y-%m-%d'
  else
    date -u -j -f '%Y-%m-%d' "$d" -v+1d '+%Y-%m-%d'
  fi
}

days_since_iso() {
  local iso="$1"

  python3 - "$iso" <<'PY'
import sys
from datetime import datetime, timezone

raw = sys.argv[1].strip()
if not raw:
    print("")
    raise SystemExit(0)

raw = raw.replace("Z", "+00:00")
try:
    dt = datetime.fromisoformat(raw)
except Exception:
    print("")
    raise SystemExit(0)

if dt.tzinfo is None:
    dt = dt.replace(tzinfo=timezone.utc)

now = datetime.now(timezone.utc)
print((now - dt).days)
PY
}

PROFILE=""
REGION="us-east-1"
OUTPUT_DIR="./out/aws-account-audit"
DAYS="30"
SKIP_COST="false"
SKIP_FREETIER="false"
SKIP_ORG="false"
DEBUG="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile)
      PROFILE="${2:-}"
      shift 2
      ;;
    --profile=*)
      PROFILE="${1#*=}"
      shift
      ;;
    --region)
      REGION="${2:-}"
      shift 2
      ;;
    --region=*)
      REGION="${1#*=}"
      shift
      ;;
    --output-dir)
      OUTPUT_DIR="${2:-}"
      shift 2
      ;;
    --output-dir=*)
      OUTPUT_DIR="${1#*=}"
      shift
      ;;
    --days)
      DAYS="${2:-}"
      shift 2
      ;;
    --days=*)
      DAYS="${1#*=}"
      shift
      ;;
    --skip-cost)
      SKIP_COST="true"
      shift
      ;;
    --skip-freetier)
      SKIP_FREETIER="true"
      shift
      ;;
    --skip-org)
      SKIP_ORG="true"
      shift
      ;;
    --debug)
      DEBUG="true"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      fail "Unknown argument: $1"
      ;;
  esac
done

need_cmd aws
need_cmd jq
need_cmd python3

[[ "$DAYS" =~ ^[0-9]+$ ]] || fail "--days must be a positive integer"

mkdir -p "$OUTPUT_DIR"

AWS_CMD=(aws)
if [[ -n "$PROFILE" ]]; then
  AWS_CMD+=(--profile "$PROFILE")
fi
AWS_CMD+=(--region "$REGION")

REPORT_JSON="$OUTPUT_DIR/account-audit.json"
REPORT_TXT="$OUTPUT_DIR/account-audit.txt"
COST_BY_SERVICE_CSV="$OUTPUT_DIR/cost-by-service-mtd.csv"
FREE_TIER_CSV="$OUTPUT_DIR/free-tier-usage.csv"

RAW_DIR="$OUTPUT_DIR/raw"
mkdir -p "$RAW_DIR"

echo "{}" > "$REPORT_JSON"

log "Using AWS CLI profile: ${PROFILE:-default/current}"
log "Using region: $REGION"
log "Output dir: $OUTPUT_DIR"

# 1. Identity
IDENTITY_JSON="$RAW_DIR/sts-get-caller-identity.json"
"${AWS_CMD[@]}" sts get-caller-identity --output json > "$IDENTITY_JSON"

ACCOUNT_ID="$(jq -r '.Account // empty' "$IDENTITY_JSON")"
CALLER_ARN="$(jq -r '.Arn // empty' "$IDENTITY_JSON")"
CALLER_USER_ID="$(jq -r '.UserId // empty' "$IDENTITY_JSON")"

IDENTITY_TYPE="unknown"
SESSION_NAME=""

case "$CALLER_ARN" in
  arn:aws:iam::*:root)
    IDENTITY_TYPE="root"
    ;;
  arn:aws:iam::*:user/*)
    IDENTITY_TYPE="iam_user"
    ;;
  arn:aws:sts::*:assumed-role/*)
    IDENTITY_TYPE="assumed_role"
    SESSION_NAME="$(echo "$CALLER_ARN" | awk -F'/' '{print $NF}')"
    ;;
  arn:aws:sts::*:federated-user/*)
    IDENTITY_TYPE="federated_user"
    ;;
  arn:aws:sts::*:AWSReservedSSO_*|arn:aws:sts::*:assumed-role/AWSReservedSSO_*)
    IDENTITY_TYPE="aws_sso_assumed_role"
    ;;
esac

# Better SSO detection
if [[ "$CALLER_ARN" == *"AWSReservedSSO_"* ]]; then
  IDENTITY_TYPE="aws_sso_assumed_role"
fi

# 2. Account information
ACCOUNT_INFO_JSON="$RAW_DIR/account-get-account-information.json"
ACCOUNT_INFO_OK="false"
if run_aws_json "$ACCOUNT_INFO_JSON" account get-account-information --account-id "$ACCOUNT_ID"; then
  ACCOUNT_INFO_OK="true"
fi

ACCOUNT_NAME="$(jq -r '.AccountName // empty' "$ACCOUNT_INFO_JSON")"
ACCOUNT_CREATED_DATE="$(jq -r '.AccountCreatedDate // empty' "$ACCOUNT_INFO_JSON")"
ACCOUNT_STATE="$(jq -r '.AccountState // empty' "$ACCOUNT_INFO_JSON")"

ACCOUNT_AGE_DAYS=""
FREE_TIER_12_MONTH_ESTIMATE="unknown"

if [[ -n "$ACCOUNT_CREATED_DATE" ]]; then
  ACCOUNT_AGE_DAYS="$(days_since_iso "$ACCOUNT_CREATED_DATE")"

  if [[ "$ACCOUNT_AGE_DAYS" =~ ^[0-9]+$ ]]; then
    if (( ACCOUNT_AGE_DAYS <= 365 )); then
      FREE_TIER_12_MONTH_ESTIMATE="possibly_within_12_month_free_tier_window"
    else
      FREE_TIER_12_MONTH_ESTIMATE="outside_12_month_free_tier_window"
    fi
  fi
fi

# 3. IAM aliases
ALIASES_JSON="$RAW_DIR/iam-list-account-aliases.json"
IAM_ALIAS=""
if run_aws_json "$ALIASES_JSON" iam list-account-aliases; then
  IAM_ALIAS="$(jq -r '.AccountAliases[0] // empty' "$ALIASES_JSON")"
fi

# 4. Organizations
ORG_INFO_JSON="$RAW_DIR/organizations-describe-organization.json"
ORG_ACCOUNT_JSON="$RAW_DIR/organizations-describe-account.json"
ORG_LIST_ACCOUNTS_JSON="$RAW_DIR/organizations-list-accounts.json"

ORG_OK="false"
ORG_ROLE="unknown"
ORG_ID=""
ORG_MANAGEMENT_ACCOUNT_ID=""
ORG_MASTER_ACCOUNT_EMAIL=""
ORG_ACCOUNT_JOINED_METHOD=""
ORG_ACCOUNT_JOINED_TIMESTAMP=""

if [[ "$SKIP_ORG" != "true" ]]; then
  if run_aws_json "$ORG_INFO_JSON" organizations describe-organization; then
    ORG_OK="true"
    ORG_ID="$(jq -r '.Organization.Id // empty' "$ORG_INFO_JSON")"
    ORG_MANAGEMENT_ACCOUNT_ID="$(jq -r '.Organization.ManagementAccountId // .Organization.MasterAccountId // empty' "$ORG_INFO_JSON")"
    ORG_MASTER_ACCOUNT_EMAIL="$(jq -r '.Organization.ManagementAccountEmail // .Organization.MasterAccountEmail // empty' "$ORG_INFO_JSON")"

    if [[ "$ACCOUNT_ID" == "$ORG_MANAGEMENT_ACCOUNT_ID" ]]; then
      ORG_ROLE="management_account"
    else
      ORG_ROLE="member_account_or_delegated_admin"
    fi
  fi

  if run_aws_json "$ORG_ACCOUNT_JSON" organizations describe-account --account-id "$ACCOUNT_ID"; then
    ORG_ACCOUNT_JOINED_METHOD="$(jq -r '.Account.JoinedMethod // empty' "$ORG_ACCOUNT_JSON")"
    ORG_ACCOUNT_JOINED_TIMESTAMP="$(jq -r '.Account.JoinedTimestamp // empty' "$ORG_ACCOUNT_JSON")"
  fi
fi

# 5. Billing views
BILLING_VIEWS_JSON="$RAW_DIR/billing-list-billing-views.json"
BILLING_VIEWS_OK="false"
PRIMARY_BILLING_VIEW_ARN=""
BILLING_VIEW_TYPES=""

if run_aws_json "$BILLING_VIEWS_JSON" billing list-billing-views; then
  BILLING_VIEWS_OK="true"
  PRIMARY_BILLING_VIEW_ARN="$(jq -r '.billingViews[]? | select(.billingViewType=="PRIMARY") | .arn // empty' "$BILLING_VIEWS_JSON" | head -n 1)"
  BILLING_VIEW_TYPES="$(jq -r '[.billingViews[]?.billingViewType] | unique | join(",")' "$BILLING_VIEWS_JSON")"
fi

# 6. Free Tier API
FREE_TIER_JSON="$RAW_DIR/freetier-get-free-tier-usage.json"
FREE_TIER_OK="false"
FREE_TIER_ITEM_COUNT="0"
FREE_TIER_NEAR_OR_OVER_COUNT="0"
FREE_TIER_MAX_PERCENT=""

if [[ "$SKIP_FREETIER" != "true" ]]; then
  # Free Tier API endpoint is us-east-1.
  AWS_FT_CMD=(aws)
  if [[ -n "$PROFILE" ]]; then
    AWS_FT_CMD+=(--profile "$PROFILE")
  fi
  AWS_FT_CMD+=(--region us-east-1)

  set +e
  "${AWS_FT_CMD[@]}" freetier get-free-tier-usage --output json > "$FREE_TIER_JSON" 2>"$FREE_TIER_JSON.err"
  rc=$?
  set -e

  if [[ "$rc" -eq 0 ]]; then
    FREE_TIER_OK="true"
    FREE_TIER_ITEM_COUNT="$(jq -r '(.freeTierUsages // []) | length' "$FREE_TIER_JSON")"
    FREE_TIER_NEAR_OR_OVER_COUNT="$(jq -r '
      [
        .freeTierUsages[]?
        | select((.actualUsageAmount // 0) >= (.limit // 999999999))
      ]
      | length
    ' "$FREE_TIER_JSON")"

    FREE_TIER_MAX_PERCENT="$(jq -r '
      [
        .freeTierUsages[]?
        | select((.limit // 0) > 0)
        | ((.actualUsageAmount // 0) / (.limit // 1) * 100)
      ]
      | if length == 0 then "" else max end
    ' "$FREE_TIER_JSON")"

    {
      echo "Service,Operation,UsageType,Region,ActualUsageAmount,Limit,Unit,PercentUsed,Description"
      jq -r '
        .freeTierUsages[]?
        | [
            (.service // ""),
            (.operation // ""),
            (.usageType // ""),
            (.region // ""),
            ((.actualUsageAmount // "") | tostring),
            ((.limit // "") | tostring),
            (.unit // ""),
            (if ((.limit // 0) > 0) then (((.actualUsageAmount // 0) / (.limit // 1) * 100) | tostring) else "" end),
            (.description // "")
          ]
        | @csv
      ' "$FREE_TIER_JSON"
    } > "$FREE_TIER_CSV"
  else
    echo "{}" > "$FREE_TIER_JSON"
  fi
fi

# 7. Cost Explorer
MTD_START="$(month_start)"
TODAY="$(iso_now_date)"
END_EXCLUSIVE="$(date_plus_one "$TODAY")"
LOOKBACK_START="$(date_days_ago "$DAYS")"

COST_MTD_JSON="$RAW_DIR/ce-cost-mtd.json"
COST_BY_SERVICE_JSON="$RAW_DIR/ce-cost-by-service-mtd.json"
CREDIT_MTD_JSON="$RAW_DIR/ce-credit-mtd.json"
DAILY_COST_JSON="$RAW_DIR/ce-daily-cost-${DAYS}d.json"

COST_OK="false"
MTD_UNBLENDED_COST=""
MTD_CURRENCY=""
MTD_CREDIT_AMOUNT=""

if [[ "$SKIP_COST" != "true" ]]; then
  if run_aws_json "$COST_MTD_JSON" ce get-cost-and-usage \
    --time-period "Start=$MTD_START,End=$END_EXCLUSIVE" \
    --granularity MONTHLY \
    --metrics UnblendedCost; then

    COST_OK="true"
    MTD_UNBLENDED_COST="$(jq -r '.ResultsByTime[0].Total.UnblendedCost.Amount // empty' "$COST_MTD_JSON")"
    MTD_CURRENCY="$(jq -r '.ResultsByTime[0].Total.UnblendedCost.Unit // empty' "$COST_MTD_JSON")"
  fi

  run_aws_json "$COST_BY_SERVICE_JSON" ce get-cost-and-usage \
    --time-period "Start=$MTD_START,End=$END_EXCLUSIVE" \
    --granularity MONTHLY \
    --metrics UnblendedCost \
    --group-by Type=DIMENSION,Key=SERVICE || true

  {
    echo "Service,Amount,Currency"
    jq -r '
      .ResultsByTime[0].Groups[]?
      | [
          (.Keys[0] // ""),
          (.Metrics.UnblendedCost.Amount // "0"),
          (.Metrics.UnblendedCost.Unit // "")
        ]
      | @csv
    ' "$COST_BY_SERVICE_JSON"
  } > "$COST_BY_SERVICE_CSV"

  # Credits are represented as negative charges with RECORD_TYPE=Credit in Cost Explorer when available.
  CREDIT_FILTER="$RAW_DIR/ce-credit-filter.json"
  cat > "$CREDIT_FILTER" <<'EOF'
{
  "Dimensions": {
    "Key": "RECORD_TYPE",
    "Values": ["Credit"]
  }
}
EOF

  if run_aws_json "$CREDIT_MTD_JSON" ce get-cost-and-usage \
    --time-period "Start=$MTD_START,End=$END_EXCLUSIVE" \
    --granularity MONTHLY \
    --metrics UnblendedCost \
    --filter "file://$CREDIT_FILTER"; then
    MTD_CREDIT_AMOUNT="$(jq -r '.ResultsByTime[0].Total.UnblendedCost.Amount // empty' "$CREDIT_MTD_JSON")"
  fi

  run_aws_json "$DAILY_COST_JSON" ce get-cost-and-usage \
    --time-period "Start=$LOOKBACK_START,End=$END_EXCLUSIVE" \
    --granularity DAILY \
    --metrics UnblendedCost || true
fi

# 8. Account type inference
ACCOUNT_TYPE_INFERENCE="unknown"
ACCOUNT_TYPE_REASON=""

if [[ "$FREE_TIER_12_MONTH_ESTIMATE" == "possibly_within_12_month_free_tier_window" ]]; then
  ACCOUNT_TYPE_INFERENCE="free_tier_eligible_window_likely"
  ACCOUNT_TYPE_REASON="Account creation date is within approximately 12 months. This does not guarantee all usage is free."
elif [[ "$FREE_TIER_12_MONTH_ESTIMATE" == "outside_12_month_free_tier_window" ]]; then
  ACCOUNT_TYPE_INFERENCE="pay_as_you_go_likely"
  ACCOUNT_TYPE_REASON="Account age is over approximately 12 months. Some always-free offers may still apply, but 12-month Free Tier is likely expired."
elif [[ "$FREE_TIER_OK" == "true" && "$FREE_TIER_ITEM_COUNT" != "0" ]]; then
  ACCOUNT_TYPE_INFERENCE="free_tier_usage_visible_but_account_age_unknown"
  ACCOUNT_TYPE_REASON="Free Tier API returned usage data, but account creation date could not be confirmed."
else
  ACCOUNT_TYPE_INFERENCE="unknown"
  ACCOUNT_TYPE_REASON="Could not determine account creation date or Free Tier eligibility from available permissions."
fi

# 9. Build report JSON
jq -n \
  --arg generatedAt "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
  --arg profile "${PROFILE:-}" \
  --arg region "$REGION" \
  --arg accountId "$ACCOUNT_ID" \
  --arg callerArn "$CALLER_ARN" \
  --arg callerUserId "$CALLER_USER_ID" \
  --arg identityType "$IDENTITY_TYPE" \
  --arg sessionName "$SESSION_NAME" \
  --arg accountInfoOk "$ACCOUNT_INFO_OK" \
  --arg accountName "$ACCOUNT_NAME" \
  --arg accountCreatedDate "$ACCOUNT_CREATED_DATE" \
  --arg accountAgeDays "$ACCOUNT_AGE_DAYS" \
  --arg accountState "$ACCOUNT_STATE" \
  --arg iamAlias "$IAM_ALIAS" \
  --arg freeTier12MonthEstimate "$FREE_TIER_12_MONTH_ESTIMATE" \
  --arg accountTypeInference "$ACCOUNT_TYPE_INFERENCE" \
  --arg accountTypeReason "$ACCOUNT_TYPE_REASON" \
  --arg orgOk "$ORG_OK" \
  --arg orgRole "$ORG_ROLE" \
  --arg orgId "$ORG_ID" \
  --arg orgManagementAccountId "$ORG_MANAGEMENT_ACCOUNT_ID" \
  --arg orgManagementAccountEmail "$ORG_MASTER_ACCOUNT_EMAIL" \
  --arg orgAccountJoinedMethod "$ORG_ACCOUNT_JOINED_METHOD" \
  --arg orgAccountJoinedTimestamp "$ORG_ACCOUNT_JOINED_TIMESTAMP" \
  --arg billingViewsOk "$BILLING_VIEWS_OK" \
  --arg billingViewTypes "$BILLING_VIEW_TYPES" \
  --arg primaryBillingViewArn "$PRIMARY_BILLING_VIEW_ARN" \
  --arg freeTierOk "$FREE_TIER_OK" \
  --arg freeTierItemCount "$FREE_TIER_ITEM_COUNT" \
  --arg freeTierNearOrOverCount "$FREE_TIER_NEAR_OR_OVER_COUNT" \
  --arg freeTierMaxPercent "$FREE_TIER_MAX_PERCENT" \
  --arg costOk "$COST_OK" \
  --arg mtdStart "$MTD_START" \
  --arg endExclusive "$END_EXCLUSIVE" \
  --arg mtdUnblendedCost "$MTD_UNBLENDED_COST" \
  --arg mtdCurrency "$MTD_CURRENCY" \
  --arg mtdCreditAmount "$MTD_CREDIT_AMOUNT" \
  '{
    generatedAt: $generatedAt,
    cli: {
      profile: $profile,
      region: $region
    },
    identity: {
      accountId: $accountId,
      callerArn: $callerArn,
      callerUserId: $callerUserId,
      identityType: $identityType,
      sessionName: $sessionName
    },
    account: {
      accountInfoOk: ($accountInfoOk == "true"),
      accountName: $accountName,
      accountCreatedDate: $accountCreatedDate,
      accountAgeDays: $accountAgeDays,
      accountState: $accountState,
      iamAlias: $iamAlias,
      freeTier12MonthEstimate: $freeTier12MonthEstimate,
      accountTypeInference: $accountTypeInference,
      accountTypeReason: $accountTypeReason
    },
    organization: {
      orgOk: ($orgOk == "true"),
      orgRole: $orgRole,
      orgId: $orgId,
      managementAccountId: $orgManagementAccountId,
      managementAccountEmail: $orgManagementAccountEmail,
      joinedMethod: $orgAccountJoinedMethod,
      joinedTimestamp: $orgAccountJoinedTimestamp
    },
    billing: {
      billingViewsOk: ($billingViewsOk == "true"),
      billingViewTypes: $billingViewTypes,
      primaryBillingViewArn: $primaryBillingViewArn,
      costOk: ($costOk == "true"),
      monthToDate: {
        start: $mtdStart,
        endExclusive: $endExclusive,
        unblendedCost: $mtdUnblendedCost,
        currency: $mtdCurrency,
        creditAmountFromCostExplorer: $mtdCreditAmount
      }
    },
    freeTier: {
      freeTierApiOk: ($freeTierOk == "true"),
      itemCount: $freeTierItemCount,
      nearOrOverLimitCount: $freeTierNearOrOverCount,
      maxPercentUsed: $freeTierMaxPercent
    }
  }' > "$REPORT_JSON"

# 10. Human report
cat > "$REPORT_TXT" <<EOF
AWS Account Audit
=================

Generated:
  $(date -u '+%Y-%m-%dT%H:%M:%SZ')

AWS CLI:
  Profile: ${PROFILE:-default/current}
  Region:  $REGION

Identity:
  Account ID:    $ACCOUNT_ID
  Caller ARN:    $CALLER_ARN
  User ID:       $CALLER_USER_ID
  Identity type: $IDENTITY_TYPE
  Session name:  ${SESSION_NAME:-N/A}

Account:
  Account info API ok: $ACCOUNT_INFO_OK
  Account name:        ${ACCOUNT_NAME:-N/A}
  Account state:       ${ACCOUNT_STATE:-N/A}
  Created date:        ${ACCOUNT_CREATED_DATE:-N/A}
  Age days:            ${ACCOUNT_AGE_DAYS:-N/A}
  IAM alias:           ${IAM_ALIAS:-N/A}

Free Tier / account type inference:
  Inference: $ACCOUNT_TYPE_INFERENCE
  Reason:    $ACCOUNT_TYPE_REASON
  12-month estimate: $FREE_TIER_12_MONTH_ESTIMATE

Organization:
  Organizations API ok: $ORG_OK
  Org role:             $ORG_ROLE
  Org ID:               ${ORG_ID:-N/A}
  Management account:   ${ORG_MANAGEMENT_ACCOUNT_ID:-N/A}
  Management email:     ${ORG_MASTER_ACCOUNT_EMAIL:-N/A}
  Joined method:        ${ORG_ACCOUNT_JOINED_METHOD:-N/A}
  Joined timestamp:     ${ORG_ACCOUNT_JOINED_TIMESTAMP:-N/A}

Billing:
  Billing views API ok:       $BILLING_VIEWS_OK
  Billing view types:         ${BILLING_VIEW_TYPES:-N/A}
  Primary billing view ARN:   ${PRIMARY_BILLING_VIEW_ARN:-N/A}
  Cost Explorer API ok:       $COST_OK
  Month-to-date period:       $MTD_START to $END_EXCLUSIVE
  Month-to-date cost:         ${MTD_UNBLENDED_COST:-N/A} ${MTD_CURRENCY:-}
  Month-to-date Credit lines: ${MTD_CREDIT_AMOUNT:-N/A} ${MTD_CURRENCY:-}

Free Tier API:
  Free Tier API ok:       $FREE_TIER_OK
  Free Tier item count:   $FREE_TIER_ITEM_COUNT
  Near/over limit count:  $FREE_TIER_NEAR_OR_OVER_COUNT
  Max percent used:       ${FREE_TIER_MAX_PERCENT:-N/A}

Files:
  JSON report:          $REPORT_JSON
  Text report:          $REPORT_TXT
  Cost by service CSV:  $COST_BY_SERVICE_CSV
  Free Tier CSV:        $FREE_TIER_CSV
  Raw responses:        $RAW_DIR

Important limitations:
  - AWS does not expose a single official CLI field named account_type=Free/PayGo.
  - 12-month Free Tier eligibility is inferred from account creation date when available.
  - Cost Explorer can show applied Credit charge lines, but this script cannot guarantee remaining unused credit balance.
  - Some APIs require billing/account permissions and might fail under IAM/SSO roles without those permissions.
EOF

echo
cat "$REPORT_TXT"

echo
echo "Done."
