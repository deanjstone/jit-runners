# Bats helper (load it with `load ../../scripts/test-support/deploy-checkout`): run a copy of
# a service directory from a scratch checkout whose HEAD is what its origin's deploy branch
# holds, so the install.sh or deploy.sh under test passes scripts/require-deploy-checkout.sh
# The real checkout is never the one the guard inspects.
#
#   service_in_deploy_checkout <service-dir>
#
# Sets CHECKOUT (the scratch repo root) and SERVICE_COPY (the copy of <service-dir> inside
# it). Files copied in stay untracked, which the guard ignores.
service_in_deploy_checkout() {
    local service_dir="$1"
    CHECKOUT="$BATS_TEST_TMPDIR/checkout"
    bash "$(cd "$BATS_TEST_DIRNAME" && git rev-parse --show-toplevel)/scripts/test-support/make-deploy-checkout.sh" "$CHECKOUT"
    SERVICE_COPY="$CHECKOUT/services/$(basename "$service_dir")"
    mkdir -p "$CHECKOUT/services"
    cp -R "$service_dir" "$SERVICE_COPY"
}
