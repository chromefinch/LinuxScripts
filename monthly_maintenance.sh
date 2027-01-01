#!/bin/bash
# sudo chown root:root /usr/local/bin/monthly_maintenance.sh
# sudo chmod 700 /usr/local/bin/monthly_maintenance.sh
# sudo crontab -e
# 0 4 1 * * /bin/bash /usr/local/bin/monthly_maintenance.sh

LOG_FILE="/var/log/monthly_maintenance.log"
DOCKER_BLOCKLIST=("nextcloud" "authentik" "wazuh")

{
    echo "=========================================="
    echo "Maintenance started: $(date)"

    # --- 1. Dynamic Docker Project Discovery ---
    echo "--- Discovering Docker Compose projects ---"
    
    DOCKER_PROJECTS=()

    # Use -aq to include stopped/failed containers so broken stacks self-heal
    CONTAINER_IDS=$(docker ps -aq)

    if [ -z "$CONTAINER_IDS" ]; then
        echo "No containers found. Skipping Docker discovery."
    else
        mapfile -t DOCKER_PROJECTS < <(docker inspect --format '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' $CONTAINER_IDS | sort -u | grep -v '^$')
    fi

    if [ ${#DOCKER_PROJECTS[@]} -eq 0 ]; then
        echo "No Docker Compose projects identified."
    else 
        echo "Found projects at:"
        printf '%s\n' "${DOCKER_PROJECTS[@]}"
    fi

    # --- 2. Update Docker Containers (Before OS/Driver Updates) ---
    echo "--- Updating Docker Containers ---"
    
    for project in "${DOCKER_PROJECTS[@]}"; do
        skip_project=false
        for block_term in "${DOCKER_BLOCKLIST[@]}"; do
            if [[ "$project" == *"$block_term"* ]]; then
                echo "SKIPPING: $project (Matched blocklist: '$block_term')"
                skip_project=true
                break
            fi
        done

        if [ "$skip_project" = true ]; then
            continue
        fi

        if [ -d "$project" ]; then
            echo "Processing: $project"
            cd "$project" || continue
            
            docker compose pull
            # Recreate in-place without tearing down the whole stack
            docker compose up -d --remove-orphans
        else
            echo "Warning: Path '$project' found in labels but does not exist on disk."
        fi
    done

    # --- 3. Cleanup Docker Artifacts ---
    echo "--- Cleaning up unused Docker images ---"
    echo "--- Skipping ---"
    # docker image prune -f

    # --- 4. System Updates ---
    echo "--- Running System Updates ---"
    
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get upgrade -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold"
    apt-get autoremove -y

    # --- 5. Flatpak Maintenance ---
    if command -v flatpak &> /dev/null; then
        echo "--- Running Flatpak Updates ---"
        flatpak update -y
        echo "--- Cleaning up unused Flatpak runtimes ---"
        flatpak uninstall --unused -y
    else
        echo "Flatpak not found. Skipping."
    fi

    echo "Maintenance finished: $(date)"
    echo "Rebooting system..."
    echo "=========================================="

} >> "$LOG_FILE" 2>&1

# --- 6. Reboot ---
# Unconditional monthly reboot:
/usr/sbin/systemctl reboot

# To reboot ONLY when updates require it, comment out the line above and uncomment below:
# if [ -f /var/run/reboot-required ]; then
#     /usr/sbin/systemctl reboot
# fi
