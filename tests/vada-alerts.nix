# Behavioural check for Vada's metrics listeners and alerting stack on the
# controller. The check reads the vadad-start script that vadad's ExecStart
# names, and the vada-serve unit's ExecStart as text. Each must pass --metrics-listen
# with a loopback address. Prometheus's and Alertmanager's ExecStart and
# ExecStartPre come from the controller's evaluated units; the config files
# they name are checked with promtool and amtool, then read with yq and jq.
# Nothing here runs vadad, vada serve, Prometheus, Alertmanager or systemd.
{
  pkgs,
  controller,
}: let
  services = controller.home-manager.users.joshsymonds.systemd.user.services;
  promService = controller.systemd.services.prometheus.serviceConfig;
  amService = controller.systemd.services.alertmanager.serviceConfig;
in
  pkgs.runCommand "vada-alerts-check" {
    nativeBuildInputs = with pkgs;
      [bash coreutils gnugrep jq yq-go]
      ++ [
        controller.services.prometheus.package.cli
        controller.services.prometheus.alertmanager.package
      ];
    # ExecStart is a list of words. vadad's words are its start script path,
    # which keeps its context so the script is built into the sandbox. Serve's
    # words are only read as text, so its closure stays out of the build.
    vadaExecStart = builtins.concatStringsSep " " services.vadad.Service.ExecStart;
    serveExecStart = builtins.unsafeDiscardStringContext (builtins.concatStringsSep " " services.vada-serve.Service.ExecStart);
    # Prometheus's ExecStart keeps its context: it names the promtool-checked
    # prometheus.yml, and that build carries the rule files into the sandbox.
    # Alertmanager's ExecStartPre keeps its context for the same reason: it
    # names the amtool-checked alertmanager.yml. Alertmanager's ExecStart is
    # only read as text.
    promExecStart = promService.ExecStart;
    amExecStartPre = amService.ExecStartPre;
    amExecStart = builtins.unsafeDiscardStringContext amService.ExecStart;
  } ''
    set -euo pipefail

    CASE=setup
    fail() {
      echo "vada-alerts check [$CASE]: $1" >&2
      exit 1
    }

    # has_arg <regex> <file>: <regex> matches one whole argument in <file>.
    has_arg() {
      grep -Eq -- "(^|[[:space:]])$1([[:space:]]|$)" "$2"
    }

    # vadad's ExecStart is the store path of the vadad-start script, which
    # holds the vadad command line.
    CASE=vadad
    vadad_addr=$(grep -oE -- '--metrics-listen [^[:space:]]+' "$vadaExecStart" | cut -d' ' -f2) || fail "vadad-start has no --metrics-listen address"
    [ "$vadad_addr" = '127.0.0.1:9464' ] || fail "vadad-start listens on $vadad_addr, not 127.0.0.1:9464"

    CASE=vada-serve
    printf '%s\n' "$serveExecStart" > serve-exec-start.txt
    serve_addr=$(grep -oE -- '--metrics-listen [^[:space:]]+' serve-exec-start.txt | cut -d' ' -f2) || fail "vada serve has no --metrics-listen address"
    [ "$serve_addr" = '127.0.0.1:9465' ] || fail "vada serve listens on $serve_addr, not 127.0.0.1:9465"

    # Prometheus: loopback listener, the promtool-checked config it names, and
    # that config's scrape targets, rules and Alertmanager.
    CASE=prometheus-exec-start
    printf '%s\n' "$promExecStart" > prometheus-exec-start.txt
    prom_listen=$(grep -oE -- '--web[.]listen-address=[^[:space:]]+' prometheus-exec-start.txt) || fail "Prometheus ExecStart has no --web.listen-address"
    [ "$prom_listen" = '--web.listen-address=127.0.0.1:9090' ] || fail "Prometheus listens on $prom_listen, not 127.0.0.1:9090"
    prom_config=$(grep -oE -- '--config[.]file=[^[:space:]]+' prometheus-exec-start.txt | cut -d= -f2-) || fail "Prometheus ExecStart has no --config.file"

    CASE=prometheus-config
    promtool check config "$prom_config" || fail "promtool rejects the config Prometheus's ExecStart names"
    yq -o json "$prom_config" > prometheus.json || fail "cannot read Prometheus's config as YAML"

    CASE=scrape-targets
    printf '%s\n' "vadad $vadad_addr" "vada-serve $serve_addr" | sort > expected-targets.txt
    jq -r '.scrape_configs[] | "\(.job_name) \(.static_configs[].targets[])"' prometheus.json | sort > scrape-targets.txt
    cmp -s expected-targets.txt scrape-targets.txt || fail "scrape targets are not the two --metrics-listen addresses, one per job"

    CASE=alertmanagers
    printf '%s\n' '127.0.0.1:9093' > expected-alertmanagers.txt
    jq -r '.alerting.alertmanagers[].static_configs[].targets[]' prometheus.json > alertmanagers.txt || fail "cannot read Prometheus's alertmanagers"
    cmp -s expected-alertmanagers.txt alertmanagers.txt || fail "Prometheus does not send alerts to exactly 127.0.0.1:9093"

    CASE=rules
    [ "$(jq -r '.rule_files | length' prometheus.json)" = 1 ] || fail "Prometheus does not load exactly one rules file"
    rules_file=$(jq -r '.rule_files[0]' prometheus.json) || fail "cannot read Prometheus's rule file"
    # The rule file is a checked symlink to the source file; resolve it to the
    # source's path and require observability/vada-rules.yml inside a source.
    case "$(readlink -f "$rules_file")" in
      */observability/vada-rules.yml) ;;
      *) fail "Prometheus's rules file is not Vada's observability/vada-rules.yml" ;;
    esac
    yq -o json "$rules_file" > rules.json || fail "cannot read the rules file as YAML"
    jq -r '.groups[].rules[] | select(has("alert")) | .alert' rules.json | sort > alerts.txt
    printf '%s\n' VadaCPUHigh VadaHolderLost VadaHostInboxBehind VadaPromptHeavy VadaPromptRefused VadaPushFailing VadaStartSlow VadaWriterStalled | sort > expected-alerts.txt
    cmp -s expected-alerts.txt alerts.txt || fail "the rules file does not hold Vada's eight alerts"

    # Alertmanager: loopback listener, cluster port off, and the amtool-checked
    # config its ExecStartPre names.
    CASE=alertmanager-exec-start
    printf '%s\n' "$amExecStart" > alertmanager-exec-start.txt
    printf '%s\n' "$amExecStartPre" > alertmanager-exec-start-pre.txt
    am_listen=$(grep -oE -- '--web[.]listen-address[= ][^[:space:]]+' alertmanager-exec-start.txt) || fail "Alertmanager ExecStart has no --web.listen-address"
    [ "$am_listen" = '--web.listen-address 127.0.0.1:9093' ] || fail "Alertmanager listens on $am_listen, not 127.0.0.1:9093"
    has_arg '--cluster[.]listen-address=' alertmanager-exec-start.txt || fail "Alertmanager ExecStart lacks an empty --cluster.listen-address= that turns its cluster port off"

    CASE=alertmanager-config
    am_config=$(grep -oE -- "-i '[^']+'" alertmanager-exec-start-pre.txt | cut -d "'" -f2) || fail "Alertmanager ExecStartPre names no envsubst -i config"
    amtool check-config "$am_config" || fail "amtool rejects the config Alertmanager's ExecStartPre names"
    yq -o json "$am_config" > alertmanager.json || fail "cannot read Alertmanager's config as YAML"
    jq -e '.route.group_by == ["alertname"]' alertmanager.json > /dev/null || fail "Alertmanager does not group by alertname"
    jq -e '.route.repeat_interval == "4h"' alertmanager.json > /dev/null || fail "Alertmanager does not repeat every 4h"
    jq -e '.route.receiver == "vadad"' alertmanager.json > /dev/null || fail "the default receiver is not vadad"
    jq -e '.route.receiver as $r | (.receivers | length) == 1 and ([.receivers[] | select(.name == $r) | .webhook_configs[].url] == ["http://127.0.0.1:9464/alerts"])' alertmanager.json > /dev/null || fail "the one receiver does not post to http://127.0.0.1:9464/alerts"

    touch $out
  ''
