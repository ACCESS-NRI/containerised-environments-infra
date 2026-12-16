### Useful functions

function error() {
    # Print an error message to stderr
    echo "Error: $*" >&2
}

### Exit hooks
# Exit hooks are commands or functions that run when the shell that sourced this file exits.
# They are used to ensure certain actions are always performed before the shell exits (e.g., cleanup steps)
#
# Each hook is stored as a script file in the exit hooks directory ($_EXIT_HOOKS_DIR), named
# `<priority>_<sequence_number>.sh`. If a hook is a function, the file contains the function definition
# (as it is when the hook is registered) followed by the call to the function, so the hook is self-contained.
# The description of the hook is stored next to it, in a `<priority>_<sequence_number>.desc` file.
# When the shell exits, the _run_exit_hooks function collates all the hooks into one script,
# with the hooks sorted by priority (from highest to lowest) and then by registration order, prints it,
# runs it and deletes the exit hooks directory. Each hook runs in its own subshell and,
# if it fails, the exit status of the shell is set to 1 (if it was 0).
#
# The exit hooks directory is exported and shared by all the processes started by the outermost shell that sources
# this file, so hooks registered by a child process will run when the outermost shell exits,
# not when the child process exits. Since they run in the outermost shell, a hook registered by a child process
# cannot refer to functions or variables that are only defined within that child process (apart from the function
# registered as hook itself, whose definition is stored with the hook).
# This does not apply to subshells, like `$(...)`, that inherit everything from the shell that created them
#
# Named constant priorities for the register_exit_hook function
export EXIT_HOOK_PRIORITY_FIRST=90 # Runs first (Used for setup commands)
export EXIT_HOOK_PRIORITY_BEFORE_LAST=20 # Runs before last (Used for commands that are not cleanup-related but should run after most other commands, e.g., production of hpc deployment info json file)
export EXIT_HOOK_PRIORITY_LAST=10 # Runs last (Used for cleanup commands)

function register_exit_hook() {
    # Register a command or a function (hook) to be executed when the shell exits.
    #
    # Usage: register_exit_hook CMD PRIORITY DESCRIPTION
    #   CMD         - The command to run when the shell exits. It can be a function defined in the calling
    #                 script, any command (with arguments), or even a multiline script.
    #                 If the first word of CMD is a function, the definition of that function is registered
    #                 together with CMD (so it is logged when the hooks run, and it does not depend on the
    #                 function still being defined, e.g. when registered by a child process).
    #                 The hook runs in its own subshell, so it has access to the variables and functions of
    #                 the shell that runs the hooks, but it cannot change them, and an `exit` within the hook
    #                 only ends that hook.
    #   PRIORITY    - Integer number (0-999999999) defining the execution order.
    #                 Higher runs first, lower runs last. Hooks with the same priority run in registration order.
    #   DESCRIPTION - Text describing the hook. It is added as a comment before the
    #                 hook in the collated script, so it is logged when the hooks run.
    #
    # Note: within a hook, to refer to the exit status of the entire script use `$_exit_status`
    # instead of `$?` (that would be the exit status of the previous command, not of the script).
    #
    # If a hook fails and $_exit_status is 0, $_exit_status will be updated to 1, so following
    # hooks can know that something failed. The shell exit status will be `$_exit_status` once all hooks have run.
    #
    # Hooks registered by a running hook run in a following round, after the current hooks have all run.
    #
    # Examples:
    #   register_exit_hook my_fun 10 "Have fun"
    #   register_exit_hook some_fun 90 "Have some fun first"
    #   register_exit_hook my_other_fun 50 "Have another bit of fun"
    #   register_exit_hook 'rm -vf /tmp/some_file' 90 "Remove a temporary file"
    #
    #   will run in this order (order shown by description):
    # 1. `Have fun`
    # 2. `Remove a temporary file`
    # 3. `Have another bit of fun`
    # 4. `Have fun`

    local cmd priority description seq hook_file description_file first_word

    cmd="$1"
    priority="$2"
    description="$3"

    # The priority is used in the hook file name to define the execution order
    if [[ ! "$priority" =~ ^[1-9][0-9]{0,8}$ ]]; then
        error "invalid exit hook priority '$priority'. It must be an integer between 1 and 999999999."
        return 1
    fi
    
    # Description cannot be blank
    if [[ -z "$description" ]] || [[ "$description" =~ ^[[:space:]]*$ ]]; then
        error "invalid exit hook description '$description'. It cannot be blank."
        return 1
    fi

    # Get the next sequence number, to keep hooks with the same priority in registration order.
    # The counter is kept in a file (and not in a variable) so it can be shared with subshells and child processes.
    seq=$(( $(<"$_EXIT_HOOKS_SEQ_FILE") + 1 ))
    # Update the sequence number file with the new value
    echo "$seq" > "$_EXIT_HOOKS_SEQ_FILE"

    # Hook file path: `$_EXIT_HOOKS_DIR/<priority>_<seq>.sh`
    hook_file="$_EXIT_HOOKS_DIR/${priority}_${seq}.sh"
    # Hook description file path (it is not matched by the hooks pattern in _run_exit_hooks)
    description_file="${hook_file%.sh}.desc"

    # Get the first word of the command (ignoring leading whitespace), to check if it is a function
    first_word="${cmd#"${cmd%%[![:space:]]*}"}"
    first_word="${first_word%%[[:space:]]*}"

    # Store the description (it is added to the collated script, as a comment, before the hook)
    printf '%s\n' "$description" > "$description_file"

    # Store the hook
    {
        # If the command is a function, store its definition (it is printed as `name () { ... }`)
        if [[ -n "$first_word" ]] && declare -F -- "$first_word" > /dev/null; then
            declare -f -- "$first_word"
        fi
        # Command
        printf '%s\n' "$cmd"
    } > "$hook_file"
}

function _run_exit_hooks() {
    # Runs all the registered exit hooks when the shell exits
    # This function is set as the EXIT trap of the shell that sources this file.
    # The hooks are collated in one script, which is printed and then executed.
    # Finally, the exit hooks directory is deleted and the shell exits with the exit status.

    # `$?` must be captured before running any other command, as it is the exit status of the script
    local _exit_status=$?
    local collated_script hook_file hook_name description_file hook_number=0

    # We are exiting anyway, so make sure that a failing command does not stop the hooks or the deletion of the hooks directory
    set +e
    # Make sure that globbing expands to nothing if no path is found.
    # This allows us to use a glob pattern to find the hooks without having to check if any exist first.
    shopt -s nullglob

    collated_script="$_EXIT_HOOKS_DIR/collated.sh"

    # Hooks can register other hooks. Those are not part of the
    # current round of hooks, so we keep running rounds until there are no new hooks to run.
    while true; do
        # Get the hook files sorted from highest to lowest by priority (first field) and, for the same priority,
        # from lowest to highest by sequence number (second field), i.e. registration order.
        # Both fields are compared numerically (`n`)
        local hook_files=()
        while IFS= read -r hook_name; do
            if [[ -n "$hook_name" ]]; then
                hook_files+=("$_EXIT_HOOKS_DIR/$hook_name")
            fi
        done < <(find "$_EXIT_HOOKS_DIR" -maxdepth 1 -type f -name '[0-9]*.sh' -printf '%f\n' \
                 | LC_ALL=C sort -t_ -k1,1nr -k2,2n)
        if [[ "${#hook_files[@]}" -eq 0 ]]; then
            # If there are no more hooks break the loop
            break
        fi

        # Collate all the hooks into one script.
        # Each hook runs in its own subshell and, if it fails and the exit status was 0, the exit status is updated to 1.
        {
            echo '# If a hook fails and the exit status was 0, set the exit status to 1'
            echo '_hook_failed() { if [[ "$_exit_status" -eq 0 ]]; then _exit_status=1; fi; }'
            echo
            for hook_file in "${hook_files[@]}"; do
                # Hooks are numbered in order of execution (the numbering continues across rounds of hooks)
                hook_number=$((hook_number + 1))
                description_file="${hook_file%.sh}.desc"
                echo "# --- Hook n. $hook_number ---"
                # Description, as comments (one for each line)
                if [[ -f "$description_file" ]]; then
                    sed 's/^/# /' "$description_file"
                fi
                echo '('
                cat "$hook_file"
                echo ') || _hook_failed'
                echo
                # The hook is now part of the collated script
                rm -f "$hook_file" "$description_file"
            done
        } > "$collated_script"

        # Log the script that will run, and then run it
        echo "========================================================"
        echo "BEGINNING OF EXIT HOOKS (exit status: $_exit_status)"
        echo "========================================================"
        cat "$collated_script"
        echo "--------------------------------------------------------"
        
        if ! source "$collated_script"; then
            if [[ "$_exit_status" -eq 0 ]]; then _exit_status=1; fi
        fi
    done

    # Delete the exit hooks directory
    rm -rf -- "$_EXIT_HOOKS_DIR"

    # Exit with the $_exit_status
    exit "$_exit_status"
}

# Create the exit hooks directory and set the EXIT trap that runs the hooks when the shell exits.
# This is only done by the outermost shell that sources this file: the directory is exported, so any
# process started by that shell (e.g., a child script that also sources this file) finds it already set,
# so it shares the same directory and does not set its own EXIT trap. This way, hooks registered by any of
# them all run (in priority order) when the outermost shell exits, and not when the child process exits.
if [[ -z "${_EXIT_HOOKS_DIR:-}" || ! -d "$_EXIT_HOOKS_DIR" ]]; then
    export _EXIT_HOOKS_DIR=$(mktemp -d)
    export _EXIT_HOOKS_SEQ_FILE="$_EXIT_HOOKS_DIR/.seq"
    # Initialise the sequence number file
    echo 0 > "$_EXIT_HOOKS_SEQ_FILE"
    trap _run_exit_hooks EXIT
fi

function mktemp_with_cleanup() {
    # Create a temporary file and register it for deletion on script exit.
    # Returns the path to the temporary file.
    local tmp_file
    tmp_file=$(mktemp)
    register_exit_hook "rm -vf -- $(printf '%q' "$tmp_file")" "$EXIT_HOOK_PRIORITY_LAST" "Delete temporary file '$tmp_file'"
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