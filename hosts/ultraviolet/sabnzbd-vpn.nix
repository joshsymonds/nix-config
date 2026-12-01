{
  pkgs,
  config,
  ...
}: let
  exit = config.services.vpn-exit.containerName;
  provider = config.services.vpn-exit.serviceProvider;
in {
  # SABnzbd inside the host's VPN exit (vpn-exit.nix), behind gluetun's
  # killswitch.
  virtualisation.oci-containers = {
    backend = "podman";

    containers = {
      # The exit owns the netns, so SABnzbd's web interface is published on it.
      ${exit}.ports = ["8080:8080"];

      # SABnzbd container - routes through the exit
      sabnzbd = {
        image = "docker.io/linuxserver/sabnzbd:5.1.3";

        environment = {
          PUID = "1000";
          PGID = "1000";
          TZ = "America/Los_Angeles";
          # SABnzbd environment variables for aggressive cleanup
          SABNZBD_CLEANUP_LIST = "true"; # Clean up list files after download
          SABNZBD_SCRIPT_DIR = "/config/scripts";
        };

        volumes = [
          "/var/lib/sabnzbd:/config" # Config with secrets
          "/var/cache/sabnzbd:/downloads" # Local SSD for temp files (fast!)
          "/mnt/video/sabnzbd/completed:/mnt/video/sabnzbd/completed" # NFS mount path matches host
          # The games category completes here, on the same NFS mount as the
          # Questarr library, so Questarr can hardlink instead of copy.
          "/mnt/games/sabnzbd:/mnt/games/sabnzbd"
        ];

        # Use the exit's network stack - this is the key!
        dependsOn = [exit];
        extraOptions = [
          "--network=container:${exit}" # The exit's network (VPN + killswitch)

          # Performance optimizations
          "--cpu-shares=2048" # Higher CPU priority
          "--memory=6g" # Plenty of RAM for unpacking
          "--memory-swap=6g" # No swap (use RAM only)
        ];

        autoStart = true;
      };
    };
  };

  # Ensure directories exist with proper permissions
  systemd = {
    # The completed-downloads bind source lives on the NFS automount. Without
    # this ordering, a container started before the share is reachable binds
    # the bare local directory and silently fills the root disk.
    services.podman-sabnzbd.unitConfig.RequiresMountsFor = [
      "/mnt/video/sabnzbd/completed"
      "/mnt/games/sabnzbd"
    ];

    tmpfiles.rules = [
      # SABnzbd directories
      "d /var/lib/sabnzbd 0755 1000 1000 -"
      "d /var/lib/sabnzbd/admin 0755 1000 1000 -"
      "d /var/lib/sabnzbd/logs 0755 1000 1000 -"
      "d /var/lib/sabnzbd/scripts 0755 1000 1000 -"
      "d /var/cache/sabnzbd 0755 1000 1000 -"
      "d /var/cache/sabnzbd/incomplete 0755 1000 1000 -"
    ];

    # Deploy post-processing script for SABnzbd
    services.sabnzbd-deploy-scripts = {
      description = "Deploy post-processing scripts to SABnzbd";
      wantedBy = ["multi-user.target"];
      after = ["podman-sabnzbd.service"];

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = let
          postCleanupScript = pkgs.writeScript "sabnzbd-post-cleanup.sh" ''
            #!${pkgs.bash}/bin/bash
            # SABnzbd post-processing script for aggressive cleanup
            # This script is called by SABnzbd after each download completes

            # SABnzbd passes these parameters:
            # $1 = Directory of the completed download
            # $2 = NZB name (without .nzb)
            # $3 = Clean NZB name
            # $4 = Indexer report number
            # $5 = Category
            # $6 = Group (0=alt.binaries, ...)
            # $7 = Status (0=OK, 1=failed verification, 2=failed unpack, 3=password, ...)

            DOWNLOAD_DIR="$1"
            STATUS="$7"

            echo "[$(${pkgs.coreutils}/bin/date)] Post-processing cleanup for: $DOWNLOAD_DIR"

            # Only run cleanup if download was successful
            if [ "$STATUS" = "0" ]; then
                echo "Download successful, cleaning up temp files..."

                # Clean up par2 files (already used for verification)
                ${pkgs.findutils}/bin/find "$DOWNLOAD_DIR" -name "*.par2" -delete 2>/dev/null || true

                # Clean up sample files (usually not needed)
                ${pkgs.findutils}/bin/find "$DOWNLOAD_DIR" -type f \( -iname "*sample*" -o -iname "*proof*" \) -size -100M -delete 2>/dev/null || true

                # Clean up .nfo, .sfv, .txt files (metadata)
                ${pkgs.findutils}/bin/find "$DOWNLOAD_DIR" -type f \( -iname "*.nfo" -o -iname "*.sfv" -o -iname "*.txt" \) -delete 2>/dev/null || true

                # Clean up empty directories
                ${pkgs.findutils}/bin/find "$DOWNLOAD_DIR" -type d -empty -delete 2>/dev/null || true

                echo "Cleanup complete for successful download"
            else
                echo "Download failed (status: $STATUS), keeping files for troubleshooting"
            fi

            # Always clean up old incomplete downloads from temp directory
            TEMP_DIR="/var/cache/sabnzbd/incomplete"
            if [ -d "$TEMP_DIR" ]; then
                # Remove incomplete downloads older than 2 hours
                ${pkgs.findutils}/bin/find "$TEMP_DIR" -maxdepth 1 -type d -mmin +120 -exec ${pkgs.coreutils}/bin/rm -rf {} + 2>/dev/null || true

                # Check disk usage and alert if high
                USAGE=$(${pkgs.coreutils}/bin/df "$TEMP_DIR" | ${pkgs.gawk}/bin/awk 'NR==2 {print int($5)}')
                if [ "$USAGE" -gt 75 ]; then
                    echo "WARNING: Temp directory usage at ''${USAGE}%"
                    # Remove even newer files if critically low on space
                    ${pkgs.findutils}/bin/find "$TEMP_DIR" -maxdepth 1 -type d -mmin +30 -exec ${pkgs.coreutils}/bin/rm -rf {} + 2>/dev/null || true
                fi
            fi

            # Exit with success so SABnzbd continues processing
            exit 0
          '';
        in
          pkgs.writeScript "deploy-scripts" ''
            #!${pkgs.bash}/bin/bash

            # Copy post-processing script to SABnzbd scripts directory
            ${pkgs.coreutils}/bin/cp ${postCleanupScript} /var/lib/sabnzbd/scripts/post-cleanup.sh
            ${pkgs.coreutils}/bin/chmod 755 /var/lib/sabnzbd/scripts/post-cleanup.sh
            ${pkgs.coreutils}/bin/chown 1000:1000 /var/lib/sabnzbd/scripts/post-cleanup.sh

            echo "Post-processing scripts deployed"
            echo "Configure in SABnzbd: Settings -> Categories -> Default -> Script: post-cleanup.sh"
          '';
      };
    };
  };

  # Cleanup service for SABnzbd temp files. Only touches job directories that
  # are NOT in SABnzbd's queue — a paused queue's partial downloads and
  # __ADMIN__ metadata must survive, or every queued job is corrupted on
  # resume (this happened Aug 2026: queue paused 6 days, cleanup ate it).
  systemd.services.sabnzbd-temp-cleanup = {
    description = "Clean up orphaned SABnzbd temporary files";

    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeScript "cleanup-sabnzbd-temp" ''
        #!${pkgs.bash}/bin/bash
        set -euo pipefail

        TEMP_DIR="/var/cache/sabnzbd"
        INCOMPLETE_DIR="$TEMP_DIR/incomplete"
        INI="/var/lib/sabnzbd/sabnzbd.ini"

        echo "[$(date)] Starting SABnzbd temp cleanup"

        # Get filesystem usage percentage
        USAGE=$(${pkgs.coreutils}/bin/df "$TEMP_DIR" | ${pkgs.gawk}/bin/awk 'NR==2 {print int($5)}')
        echo "Filesystem usage: $USAGE%"

        API_KEY=$(${pkgs.gnugrep}/bin/grep -oP '^api_key = \K.*' "$INI" 2>/dev/null || true)
        QUEUE_JSON=""
        if [ -n "$API_KEY" ]; then
          QUEUE_JSON=$(${pkgs.curl}/bin/curl -sf --max-time 10 "http://localhost:8080/api?mode=queue&output=json&apikey=$API_KEY" || true)
        fi

        if [ -z "$QUEUE_JSON" ]; then
          # Fail safe: without the queue we can't tell live jobs from orphans.
          echo "⚠️  Cannot query SABnzbd queue; skipping incomplete-dir cleanup"
        else
          ACTIVE_JOBS=$(echo "$QUEUE_JSON" | ${pkgs.jq}/bin/jq -r '.queue.slots[].filename')

          # Orphans must be at least this old before deletion, by disk pressure
          if [ "$USAGE" -gt 80 ]; then
            MIN_AGE_MIN=60
          elif [ "$USAGE" -gt 60 ]; then
            MIN_AGE_MIN=360
          else
            MIN_AGE_MIN=1440
          fi

          for dir in "$INCOMPLETE_DIR"/*/; do
            [ -d "$dir" ] || continue
            name=$(${pkgs.coreutils}/bin/basename "$dir")
            if echo "$ACTIVE_JOBS" | ${pkgs.gnugrep}/bin/grep -qxF "$name"; then
              continue
            fi
            if [ -n "$(${pkgs.findutils}/bin/find "$dir" -maxdepth 0 -mmin +$MIN_AGE_MIN)" ]; then
              echo "Removing orphaned job dir: $name"
              ${pkgs.coreutils}/bin/chmod -R u+w "$dir" 2>/dev/null || true
              ${pkgs.coreutils}/bin/rm -rf "$dir"
            fi
          done

          # If SABnzbd paused itself for disk space that has since recovered,
          # resume it (fulldisk_autoresume covers most cases; this is the
          # backstop so a pause can never strand the queue for days again).
          PAUSED=$(echo "$QUEUE_JSON" | ${pkgs.jq}/bin/jq -r '.queue.paused')
          USAGE=$(${pkgs.coreutils}/bin/df "$TEMP_DIR" | ${pkgs.gawk}/bin/awk 'NR==2 {print int($5)}')
          if [ "$PAUSED" = "true" ] && [ "$USAGE" -le 75 ]; then
            echo "Queue is paused and disk is healthy ($USAGE%); resuming"
            ${pkgs.curl}/bin/curl -sf "http://localhost:8080/api?mode=resume&apikey=$API_KEY" >/dev/null || true
          fi
        fi

        # Always clean up SABnzbd's admin/history if it gets too large
        ADMIN_DIR="/var/lib/sabnzbd/admin"
        if [ -d "$ADMIN_DIR" ]; then
            # Remove old SABnzbd logs (keep last 7 days)
            ${pkgs.findutils}/bin/find "$ADMIN_DIR" -name "*.log*" -mtime +7 -delete 2>/dev/null || true
            ${pkgs.findutils}/bin/find "/var/lib/sabnzbd/logs" -name "*.log*" -mtime +7 -delete 2>/dev/null || true
        fi

        # Report final usage
        FINAL_USAGE=$(${pkgs.coreutils}/bin/df "$TEMP_DIR" | ${pkgs.gawk}/bin/awk 'NR==2 {print int($5)}')
        echo "Cleanup complete. Final filesystem usage: $FINAL_USAGE%"

        # Alert if still critical
        if [ "$FINAL_USAGE" -gt 85 ]; then
            echo "❌ CRITICAL: Filesystem still over 85% after cleanup!"
            echo "   Manual intervention may be required"
            echo "   Check: du -sh $TEMP_DIR/* | sort -h"
        fi
      '';
    };
  };

  # Run cleanup every 15 minutes
  systemd.timers.sabnzbd-temp-cleanup = {
    description = "Run SABnzbd temp cleanup every 15 minutes";
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "15min";
      Persistent = true;
    };
  };

  # Emergency cleanup service (triggered when disk is nearly full)
  systemd.services.sabnzbd-emergency-cleanup = {
    description = "Emergency cleanup when disk space is critical";

    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeScript "emergency-cleanup" ''
        #!${pkgs.bash}/bin/bash

        TEMP_DIR="/var/cache/sabnzbd"

        echo "🚨 EMERGENCY CLEANUP TRIGGERED"

        # Pause SABnzbd to prevent new downloads
        ${pkgs.curl}/bin/curl -s "http://localhost:8080/api?mode=pause" || true

        # Remove ALL temp files not currently being written
        ${pkgs.findutils}/bin/find "$TEMP_DIR/incomplete" -type f ! -exec ${pkgs.lsof}/bin/lsof {} \; -delete 2>/dev/null || true

        # Clear SABnzbd's article cache
        rm -rf "$TEMP_DIR/incomplete/"*.sab 2>/dev/null || true

        # Resume SABnzbd
        sleep 5
        ${pkgs.curl}/bin/curl -s "http://localhost:8080/api?mode=resume" || true

        echo "Emergency cleanup complete"
      '';
    };
  };

  # Monitor disk space and trigger emergency cleanup if needed
  systemd.paths.sabnzbd-disk-monitor = {
    description = "Monitor disk space for SABnzbd temp directory";
    pathConfig = {
      PathModified = "/var/cache/sabnzbd";
      Unit = "sabnzbd-disk-check.service";
    };
    wantedBy = ["multi-user.target"];
  };

  systemd.services.sabnzbd-disk-check = {
    description = "Check if emergency cleanup is needed";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeScript "check-disk" ''
        #!${pkgs.bash}/bin/bash

        USAGE=$(${pkgs.coreutils}/bin/df /var/cache/sabnzbd | ${pkgs.gawk}/bin/awk 'NR==2 {print int($5)}')

        if [ "$USAGE" -gt 90 ]; then
            echo "Disk usage critical ($USAGE%), triggering emergency cleanup"
            ${pkgs.systemd}/bin/systemctl start sabnzbd-emergency-cleanup
        fi
      '';
    };
  };

  # Health check service
  systemd.services.sabnzbd-vpn-health = {
    description = "Check SABnzbd VPN connection health";
    after = ["podman-${exit}.service" "podman-sabnzbd.service"];

    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeScript "check-vpn-health" ''
        #!${pkgs.bash}/bin/bash

        echo "Checking SABnzbd VPN connection..."

        # Provider-agnostic: the public IP SABnzbd sees must be the tunnel's,
        # not the host's own. Asked from inside the SABnzbd container so we
        # know exactly what the downloader experiences.
        EXIT_IP=$(${pkgs.podman}/bin/podman exec sabnzbd curl -fsS --max-time 15 https://api.ipify.org 2>/dev/null || echo "")
        HOST_IP=$(${pkgs.curl}/bin/curl -fsS --max-time 15 https://api.ipify.org 2>/dev/null || echo "")
        if [ -z "$EXIT_IP" ]; then
          echo "❌ SABnzbd container can't reach the internet (tunnel down?)"
          exit 1
        fi
        if [ -z "$HOST_IP" ]; then
          echo "❌ Unable to determine the host's own public IP to compare against"
          exit 1
        fi
        if [ "$EXIT_IP" = "$HOST_IP" ]; then
          echo "⚠️  WARNING: SABnzbd's public IP is the host's ($HOST_IP), not the VPN's"
          exit 1
        fi

        echo "✅ SABnzbd exits through ${provider}"
        echo "   Exit IP: $EXIT_IP (host: $HOST_IP)"

        # Verify DNS from within SABnzbd
        if ${pkgs.podman}/bin/podman exec sabnzbd getent hosts news.frugalusenet.com >/dev/null 2>&1; then
          echo "✅ SABnzbd container can resolve Usenet hosts"
        else
          echo "❌ SABnzbd container cannot resolve Usenet hosts"
          exit 1
        fi

        # Check if SABnzbd is accessible from the host
        if ${pkgs.curl}/bin/curl -s http://localhost:8080 >/dev/null 2>&1; then
          echo "✅ SABnzbd web interface is accessible"
        else
          echo "❌ SABnzbd web interface is not responding"
          exit 1
        fi
      '';
    };

    # Run health check every 30 minutes
    startAt = "*:0/30";
  };
}
