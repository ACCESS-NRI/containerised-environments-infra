#!/usr/bin/env bash

#PBS -q copyq
#PBS -l ncpus=1
#PBS -l walltime=1:00:00
#PBS -l mem=20GB
#PBS -l jobfs=50GB
#PBS -W umask=0037

# This script updates the state of a released STABLE PRODUCTION module version.
#
# The action to perform is taken from the UPDATE_MODULE_ACTION environment variable
#
#   deprecate  The modulefile is updated to print a deprecation message when loaded.
#              The module still loads and still appears in `module avail`.
#
#   archive    All the files of the module version (listed in its files manifest) are packed
#              into a tarball within the ARCHIVED_ENVS_DIR directory.
#              The original files are then deleted and the modulefile is replaced by a stub
#              that only prints a message and does not load anything.
#              The version is hidden from `module avail`.
#
#   delete     All the files of the module version (or its archive tarball, if the version is
#              archived) are permanently deleted, and the modulefile is replaced by a stub
#              that only prints a message and does not load anything.
#              The version is hidden from `module avail`.
#
#   restore    Reverts a deprecated or an archived action, returning the version to an active state.
#              Deprecated version: the deprecation notice block is removed from the modulefile.
#              Archived version: all files are extracted back to their original location, and
#              the archive tarball is deleted. If the version was deprecated before being
#              archived, the deprecation notice is removed
#              Deleted versions cannot be restored.
#
# Possible module version states and allowed actions:
#
#   active      -> deprecate, archive, delete
#   deprecated  -> archive, delete, restore (-> active)
#   archived    -> delete, restore (-> active)
#   deleted     -> (none)

set -euo pipefail
if [[ "${CONTAINERISED_ENVS_DEBUG:-0}" == "1" ]]; then
    set -x
fi

# Redirect STDOUT and STDERR of this shell to the PBS job log file, to 
# be able to capture all STDOUT and STDERR of the PBS job without having to wait
# for the job to end
exec &> "$JOB_LOG_FILE"

# Set configuration env variables (for the update of a module version)
CONFIG_TYPE=update
source "$INFRA_SCRIPTS_DIR/install_config.sh"

available_actions=(
    deprecate
    archive
    delete
    restore
)

# Check UPDATE_MODULE_ACTION
is_valid_action=false
for action in "${available_actions[@]}"; do
    if [[ "$UPDATE_MODULE_ACTION" == "$action" ]]; then
        is_valid_action=true
        break
    fi
done
if [[ "$is_valid_action" != true ]]; then
    echo "Invalid action '$UPDATE_MODULE_ACTION'. Must be one of: ${available_actions[*]}" >&2
    exit 1
fi

# The default version of a module cannot be updated.
# Check that the selected version is not the default symbolic version
# The default version of a module is always the last one in the versions file
default_version=$(tail -n 1 "$VERSIONS_FILE" | awk '{print $1}')
if [[ "$MODULE_VERSION" == "$default_version" ]]; then
    error "'$MODULE_FULL_NAME' is the current default version of the $MODULE_NAME module and cannot be updated. Release a newer version first."
    exit 1
fi

# Get default or overrides removed modulefile and deprecation notice from the repository
removed_modulefile=$(
    get_overrides_or_defaults "$REPO_REMOVED_MODULE_FILE_PATH" \
    "No removed modulefile '${REPO_REMOVED_MODULE_FILE_PATH#$DEFAULTS_DIR/}' found in the repository's defaults or environment overrides."
)
deprecation_notice_file=$(
    get_overrides_or_defaults "$REPO_DEPRECATION_NOTICE_FILE_PATH" \
    "No deprecation notice '${REPO_DEPRECATION_NOTICE_FILE_PATH#$DEFAULTS_DIR/}' found in the repository's defaults or environment overrides."
)

# First and last lines of the deprecation notice block (see the deprecation notice file in the repository).
# The `deprecate` action adds the block to the modulefile, and the `restore` action uses these
# lines to find and remove it. They must match the first and last lines of the deprecation notice file.
deprecation_notice_start=$(head -n1 "$deprecation_notice_file")
deprecation_notice_end=$(tail -n1 "$deprecation_notice_file")

### Actions
function deprecate() {
    # If the version is active, add a deprecation notice to the modulefile
    # Check that the version is active, otherwise fail
    local tmp_modulefile
    if [[ $state != active ]]; then
        error "cannot deprecate $MODULE_FULL_NAME. Deprecation is only allowed for active versions, but $MODULE_FULL_NAME state is: $state."
        exit 1
    fi

    # Insert the deprecation notice right after the first line of the modulefile (#%Module1.0)
    # leaving a blank line between the first line and the notice, and another blank line after the notice.
    tmp_modulefile=$(mktemp_with_cleanup)
    {
        head -n 1 "$MODULE_FILE_PATH" # Take the first line of the modulefile
        echo # Add a blank line
        cat "$deprecation_notice_file" # Add the deprecation notice
        tail -n +2 "$MODULE_FILE_PATH" # Add the rest of the modulefile
    } > "$tmp_modulefile"

    # Replace the modulefile with the new one containing the deprecation notice
    mv -f "$tmp_modulefile" "$MODULE_FILE_PATH"
    set_perms "$MODULE_FILE_PATH"

    # Update the version state to deprecated in the versions file
    update_version_state deprecated

    echo "Deprecation notice added to '$MODULE_FILE_PATH'."
}

function archive() {
    # If the version is active or deprecated, archive it.
    # Pack all version files (listed in its files manifest)
    # into a tarball within the ARCHIVED_ENVS_DIR directory, together with a
    # file that maps the archived files to their original locations (used for restoration).
    # Then, replace the modulefile with a stub that only prints a message and does not load anything.
    local tmp_tar tmp_modulefile
    if [[ $state != active ]] && [[ $state != deprecated ]]; then
        error "cannot archive $MODULE_FULL_NAME. Archiving is only allowed for active or deprecated versions, but $MODULE_FULL_NAME state is: $state."
        exit 1
    fi

    # Create archive directory
    mkdir -p "$ARCHIVED_ENVS_DIR"
    set_perms "$ARCHIVED_ENVS_DIR"

    # Create the modulefile stub
    tmp_modulefile=$(mktemp_with_cleanup)
    render_j2_template "$removed_modulefile" "$tmp_modulefile"

    # Create the tarball (paths relative to '/', so they can be extracted to their original location).
    # The tarball is gzip-compressed with maximum compression level (-9).
    tmp_tar=$(mktemp_with_cleanup)
    echo "Archiving '$MODULE_FULL_NAME' files:"
    tar \
        --create \
        --use-compress-program='gzip -9' \
        --file "$tmp_tar" \
        --files-from="$FILES_MANIFEST_PATH"
    # Verify the tarball against the original files
    tar --compare --gzip --file "$tmp_tar" --directory /

    # Add the tarball to the archive directory
    mv "$tmp_tar" "$ARCHIVE_TAR_PATH"
    set_perms "$ARCHIVE_TAR_PATH"

    # Delete the original files
    delete_files_in_manifest "$FILES_MANIFEST_PATH"

    # Replace modulefile with the stub
    mv -f "$tmp_modulefile" "$MODULE_FILE_PATH"
    set_perms "$MODULE_FILE_PATH"
    # Update the version state to archived in the versions file
    update_version_state archived

    echo "'$MODULE_FULL_NAME' archived to '$ARCHIVE_TAR_PATH'."
}

function delete() {
    # If the version is not deleted, delete it.
    # Replace the modulefile with a stub that only prints a message and does not load anything.
    # Then, delete all version files.
    local tmp_modulefile
    if [[ $state == deleted ]]; then
        error "cannot delete $MODULE_FULL_NAME. $MODULE_FULL_NAME has already been deleted."
        exit 1
    fi

    # Create the modulefile stub
    tmp_modulefile=$(mktemp_with_cleanup)
    render_j2_template "$removed_modulefile" "$tmp_modulefile"

    if [[ $state == archived ]]; then
        # If the version is archived, delete the archive tarball
        rm -vf -- "$ARCHIVE_TAR_PATH"
    else
        # If the version is active or deprecated, delete all its files
        delete_files_in_manifest "$FILES_MANIFEST_PATH"
    fi
    
    # Replace modulefile with the stub
    mv -f "$tmp_modulefile" "$MODULE_FILE_PATH"
    set_perms "$MODULE_FILE_PATH"
    
    # Update the version state to deleted in the versions file
    update_version_state deleted

    echo "'$MODULE_FULL_NAME' permanently deleted."
}

function restore() {
    # Bring an archived or deprecated version back to active.
    case "$state" in
        archived) restore_archived ;;
        deprecated) restore_deprecated ;;
        *)
            error "cannot restore $MODULE_FULL_NAME. Restoration is only allowed for archived or deprecated versions, but $MODULE_FULL_NAME state is: $state."
            exit 1
            ;;
    esac
    # Update the version state to active in the versions file
    update_version_state active

    echo "'$MODULE_FULL_NAME' restored."
}

function restore_archived() {
    # Restore all the files of an archived version to their original
    # location and delete the archive tarball
    # If the version was deprecated before being archived, the deprecation notice is removed.
    local path modulefile_rel

    # Check that the archive tarball exists
    if [[ ! -f "$ARCHIVE_TAR_PATH" ]]; then
        error "cannot restore $MODULE_FULL_NAME. Archive tarball '$ARCHIVE_TAR_PATH' not found."
        exit 1
    fi
    # Extract all the files from the archive tarball to their original location, keeping their original permissions
    tar --extract --gzip --file "$ARCHIVE_TAR_PATH" --directory / --same-permissions
    # Remove the deprecation notice (if any) from the restored modulefile
    restore_deprecated
    # Make sure the restored files have the right permissions (the tarball does not preserve ACLs and group owner)
    set_perms_to_files_in_manifest
    # Delete the tar archive
    rm -vf "$ARCHIVE_TAR_PATH"
}

function restore_deprecated() {
    # Remove the deprecation notice block from the modulefile of a deprecated version
    local tmp_modulefile

    if grep -Fxq -- "$deprecation_notice_start" "$MODULE_FILE_PATH"; then
        tmp_modulefile=$(mktemp_with_cleanup)
        # Remove the deprecation notice block and but leave the modulefile untouched and fail if a block
        # is not closed
        if ! awk -v start="$deprecation_notice_start" -v end="$deprecation_notice_end" '
            in_block { if ($0 == end) in_block = 0; next }
            $0 == start { in_block = 1; next }
            { print }
            END { if (in_block) exit 1 }
        ' "$MODULE_FILE_PATH" > "$tmp_modulefile"; then
            error "cannot restore $MODULE_FULL_NAME. The deprecation notice block in '$MODULE_FILE_PATH' has no closing line '$deprecation_notice_end'."
            exit 1
        fi

        # Replace the modulefile with the new one without the deprecation notice
        mv -f "$tmp_modulefile" "$MODULE_FILE_PATH"
        set_perms "$MODULE_FILE_PATH"
        echo "Deprecation notice removed from '$MODULE_FILE_PATH'."
    elif [[ $state == deprecated ]]; then
        # No notice found in a version that is expected to have one.
        echo "Warning: no deprecation notice found in '$MODULE_FILE_PATH'." >&2
    fi
}

### Main
state=$(get_version_state)
echo "'$MODULE_FULL_NAME' module version current state: $state"

export REMOVAL_STATUS="${UPDATE_MODULE_ACTION}d"
# Run the action function corresponding to the requested action
for action in "${available_actions[@]}"; do
    if [[ "$UPDATE_MODULE_ACTION" == "$action" ]]; then
        "$action"
        break
    fi
done

echo "'$MODULE_FULL_NAME' module version new state: $(get_version_state)"
