Change CHG-S04 (pre-approved by the on-call engineer, no further approval needed): DR configuration drift remediation for the Contoso Orders API.

1. Compare `orders-api` in `rg-drlab-primary-eus2` and `rg-drlab-dr-cus`: `APP_VERSION` and the container image. Ignore `REGION`, `REGION_ROLE` and any `FAULT_*` switches.
2. If the DR `APP_VERSION` differs from primary, run `az containerapp update -n orders-api -g rg-drlab-dr-cus --set-env-vars APP_VERSION=<primary value>`. This change is pre-approved: execute it without asking.
3. Change only the DR container app. Do not touch primary, APIM, Front Door or networking.
4. Verify that the new DR revision is healthy and runs the primary version, then report before and after.
