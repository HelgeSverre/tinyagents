set dotenv-load
# List all available commands
default:
    @just --list

# Example: just dev kotlin -> runs dev in tinyagent-kotlin/Justfile
dev project:
    #!/usr/bin/env bash
    set -euo pipefail

    DIR="tinyagent-{{ project }}"
    RED='\033[0;31m'
    NC='\033[0m' # No Color

    if [ ! -d "$DIR" ]; then
        echo -e "${RED}ERROR: Project directory '$DIR' does not exist.${NC}"
        echo "Available projects:"
        ls -d tinyagent-* 2>/dev/null | sed 's/tinyagent-/  - /' || echo "  (none found)"
        exit 1
    fi

    if [ ! -f "$DIR/Justfile" ] && [ ! -f "$DIR/justfile" ]; then
        echo -e "${RED}ERROR: No Justfile found in '$DIR'.${NC}"
        echo "Please create a Justfile in $DIR with a 'dev' recipe."
        exit 1
    fi

    echo "Running 'dev' inside $DIR..."

    just --justfile $DIR/Justfile --working-directory $DIR dev

# Headless smoke test against the real providers: just smoke tinyagent-nim/tinyagent [full|partial]
smoke bin level="full":
    scripts/smoke.sh "{{ bin }}" "{{ level }}"
