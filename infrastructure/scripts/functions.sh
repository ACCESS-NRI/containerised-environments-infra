### Useful functions

function error() {
    # Print an error message to stderr
    echo "Error: $*" >&2
}

# Associative array for register_exit_trap_cmd function. 
# key -> value: priority -> command(s)
declare -A _trap_queue

# Accessory function to register_exit_trap_cmd
function _build_trap_cmds() {
    # We set the '_exit_status' variable at the beginning of the combined trapped commands to
    # capture the exit status of the EXIT signal.
    # This is needed because we cannot simply use `$?` directly within a command passed to
    # register_exit_trap_cmd because that would capture the exit status of the previous command
    # executed, which might be another command passed to register_exit_trap_cmd and not be the
    # original exit status of the script.
    # This way the '_exit_status' variable is available for all commands passed to 
    # register_exit_trap_cmd to refer to the original exit status of the script.
    local combined_cmds priority trap_cmd
    
    combined_cmds='_exit_status=$? ; '
    combined_cmds+='echo "========================================================" ; '
    combined_cmds+='echo "BEGINNING OF EXIT TRAPPED COMMANDS" ; '
    combined_cmds+='echo "========================================================" ; '

    # Sort _trap_queue keys (priority) numerically and build the command chain in order of priority.
    # If any registered EXIT command fails and the original exit status (_exit_status) was 0, promote it to 1
    for priority in $(echo "${!_trap_queue[@]}" | tr ' ' '\n' | sort -n); do
        while IFS= read -r trap_cmd; do
            [[ -z "$trap_cmd" ]] && continue
            combined_cmds+="if ! { $trap_cmd ; }; then "
            combined_cmds+='if [[ "$_exit_status" -eq 0 ]]; then _exit_status=1; fi ; '
            combined_cmds+="fi ; "
        done <<< "${_trap_queue[$priority]}"
    done
    # Exit with the $_exit_status
    combined_cmds+='exit "$_exit_status"'
    trap "$combined_cmds" EXIT
}

function register_exit_trap_cmd() {
    # Register a command to be executed when the EXIT signal is triggered, with a priority level
    # that determines the order of execution relative to other registered commands.
    # Lower priority numbers run first, higher numbers run last.
    # Commands with the same priority run in registration order.
    # The commands registered are executed using `trap CMDs EXIT`, where CMDs is the combination
    # of all registered commands in the correct priority order.
    # 
    # Usage: register_exit_trap_cmd CMD [PRIORITY]
    #   CMD      - The command to run when the EXIT signal is triggered
    #   PRIORITY - Integer number defininig the execution order (default: 50). 
    #              Lower runs first, higher runs last.
    #
    # Note: to refer to the exit status of the script within trap commands, use
    # `$_exit_status` instead of `$?`, as `$?` will reflect the exit status of the
    # previously executed trap command rather than the original script exit status.
    #
    # If any trap command fails and $_exit_status is 0, $_exit_status will be 
    # updated to 1.
    # The exit code of the whole EXIT registered commands will be `$_exit_status`.
    #
    # Examples:
    #   register_exit_trap_cmd "my_fun"
    #   register_exit_trap_cmd "remove_fun" 90
    #   register_exit_trap_cmd "some_fun" 10
    #   register_exit_trap_cmd "my_other_fun"
    #
    #   will be executed as `trap 'some_fun ; my_fun ; my_other_fun ; remove_fun ; ' EXIT`
    local cmd priority
    
    cmd="$1"
    priority="${2:-50}"  # default priority 50, lower runs first
    
    # Add the command to the trap queue with the specified priority
    if [[ -v _trap_queue["$priority"] ]]; then
        _trap_queue["$priority"]+=$'\n'"$cmd"
    else
        _trap_queue["$priority"]="$cmd"
    fi

    # Build the trap command based on the registered commands and their priorities
    _build_trap_cmds
}

function mktemp_with_cleanup() {
    # Create a temporary file and register it for deletion on script exit.
    # Returns the path to the temporary file.
    local tmp_file
    tmp_file=$(mktemp)
    register_exit_trap_cmd "rm -vf '$tmp_file'" $TRAP_PRIORITY_LAST
    printf '%s' "$tmp_file"
}

function is_in_array() {
    # Search an item in an array.
    # Assumes first arg as the item to search for and the others are the array
    local string item
    string="$1"
    shift
    for item in "$@"; do
        [[ "$item" == "$string" ]] && return 0
    done
    return 1
}

function add_to_files_manifest() {
    # Add a file or directory to the files manifest for the current module version.
    # Directories are recorded with a trailing '/' (added if not present).
    # If the file or directory is already listed in the manifest, it will not be added again.
    local path
    path="$1"
    if [[ ! -e "$path" ]]; then
        echo "Path '$path' not found." >&2
        return 1
    fi
    # Denote directories with a trailing slash
    if [[ -d "$path" && "$path" != */ ]]; then
        path="${path}/"
    fi
    touch "$FILES_MANIFEST_PATH"
    if ! grep -Fqx -- "$path" "$FILES_MANIFEST_PATH"; then
        echo "$path" >> "$FILES_MANIFEST_PATH"
    fi
}

function delete_files_in_manifest() {
    # Delete all files and folders associated with a version, which are listed in the manifest $1.
    local manifest_file="$1"
    if [[ ! -f "$manifest_file" ]]; then
        error "manifest file '$manifest_file' not found."
        return 1
    fi
    # Make sure to split the manifest by newlines and not by spaces (-d '\n')
    # Do not run if the manifest is empty (--no-run-if-empty)
    xargs --no-run-if-empty -d '\n' rm -vrf < "$manifest_file"
}

function set_perms() {
    # Set permissions to a provided file or directory (recursively).
    # Use the -x option to set executable permissions to files.

    local OPTIND OPTARG opt default_exec_perm exec_perm arg acls
    
    # Default permission to capital X, to set executable permissions to files only
    # if any user already has executable permissions
    default_exec_perm='X'
    while getopts ":x" opt; do
        case $opt in
            x) exec_perm=x ;;
            \?) echo "Invalid option: -$OPTARG" >&2; return 1 ;;
        esac
    done
    shift $((OPTIND - 1))
    arg="$1"

    # Change group owner of files and directories recursively
    # we use the -h option to change symbolic links themselves and not the link they point to
    chgrp -R -h "$GROUP_OWNER" "$arg"

    # reset ACLs to make sure we don't have any non-wanted ACLs
    setfacl -R -b "$arg"

    ### Directories
    # Define permissions
    acls='u::rwx' # rwx for user
    acls+=',g::r-x' # r-x for group
    acls+=',o::---' # no permissions for others
    # Define default permissions
    # (newly created files/folders within the directory will inherit these permissions)
    acls+=',d:u::rwx' # rwx for user
    acls+=',d:g::r-x' # r-x for group
    acls+=',d:o::---' # no permissions for others
    # Set permissions and setgid (newly created files/folders will inherit the group owner of the directory)
    find "$arg" -type d \
        -exec setfacl -m "$acls" {} + \
        -exec chmod g+s {} +
    
    ### Files
    # Define permissions
    acls="u::rw${exec_perm:-$default_exec_perm}" # rwx for user if -x option is provided, otherwise rwX
    acls+=",g::r-${exec_perm:-$default_exec_perm}" # r-x for group if -x option is provided, otherwise r-X
    acls+=",o::---" # no permissions for others
    # Set permissions
    find "$arg" -type f \
        -exec setfacl -m "$acls" {} +
}

function set_perms_to_files_in_manifest() {
    # Set permissions to all files and folders listed in the files manifest of the current module version.
    # We loop over the manifest lines and apply `set_perms` to each line
    local path
    if [[ ! -f "$FILES_MANIFEST_PATH" ]]; then
        error "manifest file '$FILES_MANIFEST_PATH' not found."
        return 1
    fi
    # `|| [[ -n "$path" ]]` also processes a last line that is not terminated by a newline
    while IFS= read -r path || [[ -n "$path" ]]; do
        if [[ -z "$path" ]]; then
            continue
        fi
        # Do not rely on `set -e` here, as it might be disabled (e.g. when called within an `if` condition)
        set_perms "$path" || return 1
    done < "$FILES_MANIFEST_PATH"
}

function get_overrides_or_defaults() {
    # This function checks for the existence of a correspondent override file for the default $1. 
    # If an override file exists, it returns its path. Otherwise, it returns $1.
    # $2 is used to provide an error message.

    local file overrides_file
    
    file="$1"

    # Get override file path by replacing the $DEFAULTS_DIR part of the default file path with $ENV_OVERRIDES_DIR
    overrides_file="${file/#$DEFAULTS_DIR/$ENV_OVERRIDES_DIR}"

    # If the overrides file exists, we use it, otherwise we use the default file. 
    # If neither of them exists, we raise an error.
    if [[ -f "$overrides_file" ]]; then
        file="$overrides_file"
    elif [[ ! -f "$file" ]]; then
        echo "$2" >&2
        exit 1
    fi
    printf '%s' "$file"
}

function render_j2_template() {
    # Render a jinja2 template file using environment variables as the context.
    # It takes two arguments: the path to the template file and the path to the output file.
    # The rendered output is written to the specified output file.
    local template_file output_file
    template_file="$1"
    output_file="$2"
    
    if [[ ! -f "$template_file" ]]; then
        echo "Template file '$template_file' not found." >&2
        return 1
    fi
    
    # Use the jinja2 environment to render the jinja2 template
    "$MAMBA_EXE" run \
    --prefix $J2_ENV \
    python "$INFRA_SCRIPTS_DIR/render_jinja2_template.py" \
    "$template_file" \
    "$output_file"
}

function get_version_state() {
    # Returns the state of the current released version ($MODULE_VERSION) from the current module's versions file ($VERSIONS_FILE).
    if [[ ! -f "$VERSIONS_FILE" ]]; then
        echo "Warning: versions file '$VERSIONS_FILE' not found. If this deployment is for a new module, this is expected." >&2
        return 0
    fi
    # Using `$1 "" == v ""` to ensure string comparison instead of numeric comparison.
    awk -v v="$MODULE_VERSION" '$1 "" == v "" { print $2; exit }' "$VERSIONS_FILE"
}

function update_version_state() {
    # Add or update the current module version ($MODULE_VERSION) entry in the
    # current module's versions file ($VERSIONS_FILE) with the passed state ($1).
    local state="$1"
    local tmp
    touch "$VERSIONS_FILE"
    # Create a temporary file to avoid overwriting the original if anything goes wrong during the update process.
    tmp=$(mktemp_with_cleanup)
    # Using `$1 "" == v ""` to ensure string comparison instead of numeric comparison.
    # The steps are chained with `&&` so a failure of awk never replaces the versions file
    awk -v v="$MODULE_VERSION" -v s="$state" \
        '$1 "" == v "" { print v, s; found = 1; next }
            { print } END { if (!found) print v, s }' \
        "$VERSIONS_FILE" > "$tmp" \
        && mv -f "$tmp" "$VERSIONS_FILE" \
        && set_perms "$VERSIONS_FILE"
}