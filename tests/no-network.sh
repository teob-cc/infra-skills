# shellcheck shell=bash
# Sourced by test suites. Their stand-ins answer for curl, gh, kubectl and the rest. If a real one is started
# by mistake, it finds only a closed port on this machine and no cluster. (ssh knows no proxy: a suite that
# runs a script with ssh in it needs a stand-in for it.)
# Both spellings of each name: which one a tool reads, and which wins, differs per tool.
export http_proxy=http://127.0.0.1:9 https_proxy=http://127.0.0.1:9 all_proxy=http://127.0.0.1:9
export HTTP_PROXY=$http_proxy HTTPS_PROXY=$https_proxy ALL_PROXY=$all_proxy
unset no_proxy NO_PROXY
export KUBECONFIG=/dev/null
