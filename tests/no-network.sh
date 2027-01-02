# shellcheck shell=bash
# Sourced by test suites. Their stand-ins answer for curl, gh, kubectl and the rest. If a real one is started
# by mistake, it finds only a closed port on this machine and no cluster. (ssh knows no proxy: a suite that
# runs a script with ssh in it needs a stand-in for it.)
export http_proxy=http://127.0.0.1:9 https_proxy=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 ALL_PROXY=http://127.0.0.1:9
unset no_proxy NO_PROXY
export KUBECONFIG=/dev/null
