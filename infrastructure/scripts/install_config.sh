# Sourced by the scripts that need the configuration of the containerised environments infrastructure:
#   - 'infrastructure/scripts/build_and_deploy.sh'
#   - 'infrastructure/scripts/delete_staging_files.sh'
#   - 'infrastructure/scripts/update_module_version.sh'
# The script sourcing this file must set the CONFIG_TYPE variable first, to define which parts of the
# configuration are needed (only the parts needed for that type of configuration are set up):
#   - deploy: deployment of a module version (needs the entire configuration).
#   - delete: deletion of the files of a module version, with no deployment (needs the paths configuration only).
#   - update: update of the state of a released module version (deprecate, archive, delete, restore),
#             with no deployment (needs the paths configuration and the tools to render templates).

# Some of the variables defaults in this script can be overridden for a specific environment using the
# 'environments/<env_name>/overrides/scripts/default_config.sh' file.

export MODULE_FULL_NAME="$MODULE_NAME/$MODULE_VERSION"

# Make functions available
source "$INFRA_SCRIPTS_DIR/functions.sh"

# Sanity check on CONFIG_TYPE
if ! is_in_array "$CONFIG_TYPE" deploy delete update; then
    error "invalid or missing CONFIG_TYPE '$CONFIG_TYPE'. Must be one of: deploy, delete, update."
    exit 1
fi

# Maximum number of DEVELOPMENT module versions to keep in PRODUCTION simultaneously.
# If a new deployment causes the total to exceed this limit, the oldest version is deleted.
export MAX_N_DEV_VERSIONS=3

# Sanity check on DEPLOYMENT_STAGE
if [[ "$DEPLOYMENT_STAGE" != STAGING && "$DEPLOYMENT_STAGE" != PRODUCTION ]]; then
    error "invalid DEPLOYMENT_STAGE '$DEPLOYMENT_STAGE'. Must be either 'STAGING' or 'PRODUCTION'."
    exit 1
fi

# Sanity check on MODULE_TYPE
if [[ "$MODULE_TYPE" != STABLE && "$MODULE_TYPE" != DEVELOPMENT ]]; then
    error "invalid MODULE_TYPE '$MODULE_TYPE'. Must be either 'STABLE' or 'DEVELOPMENT'."
    exit 1
fi

# Set subdirectories
staging_subdir_name=staging
development_subdir_name=prerelease
export STABLE_STAGING_BASE_DIR="$STABLE_PRODUCTION_BASE_DIR/$staging_subdir_name"
export DEVELOPMENT_STAGING_BASE_DIR="$STABLE_PRODUCTION_BASE_DIR/$development_subdir_name/$staging_subdir_name"

# Set base directory depending on the module type:
if [[ "$MODULE_TYPE" == DEVELOPMENT ]]; then
    if [[ "$DEPLOYMENT_STAGE" == PRODUCTION ]]; then
        # DEVELOPMENT PRODUCTION
        base_dir="$STABLE_PRODUCTION_BASE_DIR/$development_subdir_name"
    else
        # DEVELOPMENT STAGING
        base_dir="$DEVELOPMENT_STAGING_BASE_DIR"
    fi
else
    if [[ "$DEPLOYMENT_STAGE" == PRODUCTION ]]; then
        # STABLE PRODUCTION
        base_dir="$STABLE_PRODUCTION_BASE_DIR"
    else
        # STABLE STAGING
        base_dir="$STABLE_STAGING_BASE_DIR"
    fi
fi
export BASE_DIR="$base_dir"

### Export variables needed for all the configuration types
# Path to default files within the repository
export DEFAULTS_DIR="$REPO_PATH/defaults"
# Path to the default scripts folder wihtin the repository
default_scripts_dir="$DEFAULTS_DIR/scripts"
# Name for the containerised environments root dir
containerised_envs_root_dir_name=containerised_envs
# Name of the subdirectory where all apps will be stored
export APPS_DIR="$BASE_DIR/apps"
# Full path of the directory where the containerised environments infrastructure is stored.
containerised_envs_root_dir="$APPS_DIR/$containerised_envs_root_dir_name"
# Path to the directory containing all versions of the app
export APP_DIR="$containerised_envs_root_dir/envs/$MODULE_NAME"
# Path to the directory containing the specific version of the app
export APP_VERSION_DIR="$APP_DIR/$MODULE_VERSION"
# Files manifest name for easy module version deletion
export FILES_MANIFEST_NAME=files_manifest.txt
# Files manifest for easy module version deletion
export FILES_MANIFEST_PATH="$APP_VERSION_DIR/$FILES_MANIFEST_NAME"
# Path of the environment activation script that gets run when users load the module (on the HPC)
export ACTIVATION_SCRIPT_PATH="$APP_VERSION_DIR/env_activation.sh"
# Path of the default environment activation script within the repository
export REPO_ACTIVATION_SCRIPT_PATH="$default_scripts_dir/env_activation.sh.j2"
# Full path of the directory where all module files will be stored
export ALL_MODULES_DIR="$BASE_DIR/modules"
# Full path of the directory where the specific module will be stored
export MODULE_DIR="$ALL_MODULES_DIR/$MODULE_NAME"
# Full path of the modulefile
export MODULE_FILE_PATH="$MODULE_DIR/$MODULE_VERSION"
# Full path of the .modulerc file
export MODULERC_FILE_PATH="$MODULE_DIR/.modulerc"
# Path to the default modules directory within the repository
export REPO_MODULES_DIR="$DEFAULTS_DIR/modules"
# Path to the default modulefile within the repository
export REPO_MODULE_FILE_PATH="$REPO_MODULES_DIR/modulefile.j2"
# Path to the default .modulerc template within the repository
export REPO_MODULERC_FILE_PATH="$REPO_MODULES_DIR/.modulerc.j2"
# Path to the default removed_modulefile template within the repository
export REPO_REMOVED_MODULE_FILE_PATH="$REPO_MODULES_DIR/removed_modulefile.j2"
# Path to the default deprecation notice file within the repository
export REPO_DEPRECATION_NOTICE_FILE_PATH="$REPO_MODULES_DIR/deprecation_notice"
# File which lists all versions of a module that have been released, each together with its state 
# (active, archived, or deleted). Each line is in the form `<version> <state>`
export VERSIONS_FILE="$APP_DIR/versions"
# Directory where archived module versions are stored
export ARCHIVED_ENVS_DIR="$containerised_envs_root_dir/archived_envs/$MODULE_NAME"
# Gzip-compressed tarball containing all the files of an archived module version
export ARCHIVE_TAR_PATH="$ARCHIVED_ENVS_DIR/$MODULE_VERSION.tar.gz"

### Logic that runs only if a deployment or an update of a module version is taking place
if is_in_array "$CONFIG_TYPE" deploy update; then
    # Path to the repository environment directory
    env_folder="$REPO_PATH/environments/$MODULE_NAME"
    # Path to the repository environment overrides directory
    export ENV_OVERRIDES_DIR="$env_folder/overrides"

    # Source the specific environment configuration
    default_config_file="$default_scripts_dir/default_config.sh"
    default_env_config_file=$(
        get_overrides_or_defaults "$default_config_file" \
        "No environment configuration script '${default_config_file#$DEFAULTS_DIR/}' found in the repository's defaults or environment overrides."
    )
    source "$default_env_config_file"

    # Temporary working directory to build the Python environment
    export TEMP_WORKING_DIR="$(mktemp -d)"
    # Clean up temporary directory on exit, but preserve it if there was an error and debugging is enabled
    temp_dir_cleanup() {
        # _exit_status variable is initialised within the _run_exit_hooks function
        if [ $_exit_status -ne 0 ] && [[ "${CONTAINERISED_ENVS_DEBUG:-0}" == 1 ]]; then
            return 0
        else
            echo "Cleaning up temporary directory '$TEMP_WORKING_DIR'"
            rm -vrf "$TEMP_WORKING_DIR"
        fi
    }
    register_exit_hook temp_dir_cleanup $EXIT_HOOK_PRIORITY_LAST "Delete the temporary working directory"

    ### Micromamba initialisation
    export MAMBA_EXE="${MAMBA_EXE:-}"
    # Set MAMBA_ROOT_PREFIX to a temporary directory within the TEMP_WORKING_DIR
    # MAMBA_ROOT_PREFIX in our case only controls conda packages caching
    export MAMBA_ROOT_PREFIX="$TEMP_WORKING_DIR/micromamba_root"
    mkdir -p "$MAMBA_ROOT_PREFIX"
    # If MAMBA_EXE is not defined or not found, a temporary micromamba executable gets installed
    # for the build/deployment.
    if [ ! -x "$MAMBA_EXE" ]; then
        echo "Micromamba executable '$MAMBA_EXE' not found or not executable."
        echo "Installing micromamba's latest version:"
        mamba_temp_exe="$MAMBA_ROOT_PREFIX/micromamba"
        mamba_download_url='https://micro.mamba.pm/api/micromamba/linux-64/latest'
        curl -L "$mamba_download_url" | tar -xvjO bin/micromamba > "$mamba_temp_exe"
        # Set executable permissions to the micromamba executable
        set_perms -x "$mamba_temp_exe"
        MAMBA_EXE="$mamba_temp_exe"
    fi
    echo "Using micromamba executable: $MAMBA_EXE"
    # Create jinja2 environment for build-time templating
    export J2_ENV="$TEMP_WORKING_DIR/jinja2_env"
    "$MAMBA_EXE" create \
        -y \
        --prefix "$J2_ENV" \
        --no-rc \
        -c conda-forge \
        -c nodefaults \
        jinja2
fi

### Logic that runs only if a deployment is taking place
if [[ "$CONFIG_TYPE" == deploy ]]; then
    # Create base directory if not present
    mkdir -pv "$BASE_DIR"

    # Absolute path where the environment will be located within the container
    # This path is added as an overlay when overlaying the squashfs to the container
    export INTERNAL_ENV_DIR=${INTERNAL_ENV_DIR:-"/$containerised_envs_root_dir_name/$MODULE_FULL_NAME"}
    # Sanity check on INTERNAL_ENV_DIR being an absolute path
    if [[ "$INTERNAL_ENV_DIR" != /* ]]; then
        echo "INTERNAL_ENV_DIR must be an absolute path (must start with a forward slash). Got '$INTERNAL_ENV_DIR'" >&2
    fi
    # Absolute path where the environment binaries will be located within the container
    export INTERNAL_ENV_BIN_DIR="$INTERNAL_ENV_DIR/bin"

    # Temporary directory where the environment is created
    export TEMP_ENV_DIR="${TEMP_WORKING_DIR}${INTERNAL_ENV_DIR}"



    # Path to the bin directory where all the containerised environment binaries are stored
    export ENV_BIN_DIR="$APP_VERSION_DIR/bin"

    # Set launcher script name
    export LAUNCHER_SCRIPT_NAME=launcher.sh
    # Path to the launcher script
    export LAUNCHER_SCRIPT_PATH="$ENV_BIN_DIR/$LAUNCHER_SCRIPT_NAME"
    # Path to the defaults launcher script within the repository
    export REPO_LAUNCHER_SCRIPT_PATH="$default_scripts_dir/launcher.sh.j2"

    # Path of the deployment post script
    export DEPLOYMENT_POST_SCRIPT_PATH="$default_scripts_dir/deployment_post_script.sh"

    # Path to the defaults built container image in the repository.
    # This image is automatically built by the build_container_image.yml workflow
    export REPO_CONTAINER_IMAGE_PATH="$DEFAULTS_DIR/container/base_image.sif"
    # Path to the container image to be used at runtime
    export RUNTIME_CONTAINER_IMAGE_PATH="$APP_VERSION_DIR/$(basename "$REPO_CONTAINER_IMAGE_PATH")"

    # Name of the created squashfs file
    export SQSH_FILENAME=overlay.sqsh
    # Full path to the created squashfs file in the temporary directory
    export TEMP_SQSH_FILE_PATH="$TEMP_WORKING_DIR/$SQSH_FILENAME"
    # Full path to the squashfs file
    export SQSH_FILE_PATH="$APP_VERSION_DIR/$SQSH_FILENAME"


    # Name of the environment lock file
    env_lock_filename=env_spec_lock.yml
    # Full path to the environment lock file
    export ENV_LOCK_FILE_PATH="$APP_VERSION_DIR/$env_lock_filename"
    # Environment specification file
    if [[ "$DEPLOYMENT_STAGE" == PRODUCTION ]]; then
        # If the deployment is for PRODUCTION, use the specification lock file produced in the STAGING deployment
        if [[ "$MODULE_TYPE" == STABLE ]]; then
            # For a STABLE module, take the ENV_LOCK_FILE_PATH and replace the initial BASE_DIR with the STABLE_STAGING_BASE_DIR
            env_spec_path=$STABLE_STAGING_BASE_DIR/${ENV_LOCK_FILE_PATH#$BASE_DIR/}
        else
            # For a DEVELOPMENT module, take the ENV_LOCK_FILE_PATH and replace the initial BASE_DIR with the DEVELOPMENT_STAGING_BASE_DIR
            env_spec_path=$DEVELOPMENT_STAGING_BASE_DIR/${ENV_LOCK_FILE_PATH#$BASE_DIR/}
        fi
        if [ ! -f "$env_spec_path" ]; then
            error "staging environment lock file '$env_spec_path' not found!"
            exit 1
        fi
    else
        # If the deployment is for STAGING, use the specification from the repository
        if [[ "$MODULE_TYPE" == STABLE ]]; then
            # 'environment.yml' for STABLE modules
            env_spec_path="$env_folder/environment.yml"
        else
            #' environment_dev.yml' for DEVELOPMENT modules
            env_spec_path="$env_folder/environment_dev.yml"
        fi
        if [ ! -f "$env_spec_path" ]; then
            error "environment file '${env_spec_path#$REPO_PATH/}' not found in the repository!"
            exit 1
        fi
    fi
    export ENV_FILE="$env_spec_path"

    # Set ENV_PROMPT_MODIFIER
    export ENV_PROMPT_MODIFIER="${ENV_PROMPT_MODIFIER:-"($MODULE_FULL_NAME)"}"

    ### jq initialisation
    # If the jq executable is not found or not executable, the latest version is installed in the TEMP_WORKING_DIR directory
    if [ ! -x "$JQ_EXE" ]; then
        if [ -z "$JQ_EXE" ]; then
            echo "jq executable not provided."
        elif [ ! -f "$JQ_EXE" ]; then
            echo "jq executable '$JQ_EXE' not found."
        else
            echo "jq executable '$JQ_EXE' is not executable."
        fi
        # Set JQ_EXE within the temporary directory TEMP_WORKING_DIR
        JQ_EXE="$TEMP_WORKING_DIR/jq"
        jq_download_url='https://github.com/jqlang/jq/releases/latest/download/jq-linux-amd64'
        echo "Installing jq's latest version:"
        curl -L "$jq_download_url" --output "$JQ_EXE"
        # Set executable permissions to the jq executable
        set_perms -x "$JQ_EXE"
    fi

    ### Other settings
    # Don't include user local Python packages in the Python environment
    export PYTHONNOUSERSITE=${PYTHONNOUSERSITE:-true}
    # Disable Python's bytecode cache (.pyc files)
    export PYTHONDONTWRITEBYTECODE=${PYTHONDONTWRITEBYTECODE:-1}

    # Set directories to bind to the container using --bind
    bind_dirs=(
        /etc
        /half-root
        /local
        /ram
        /run
        /system
        /usr
        /var/lib/sss
        /var/lib/rpm
        /var/run/munge
        /sys/fs/cgroup
        /iointensive
        /home
    )
    valid_bind_dirs=()
    for bind_dir in "${bind_dirs[@]}"; do
    [ -d "$bind_dir" ] && valid_bind_dirs+=("$bind_dir")
    done
    # Join bind_dirs together with a comma. 
    export BIND_STR=$(IFS=,; printf '%s\n' "${valid_bind_dirs[*]}")

    # Additional paths to squashfs environments to overlay to the container at runtime using --overlay
    # Different paths should be separated by a comma
    # (e.g., `/path/to/firs/env.sqsh,/path/to/another/environment.sqsh`)
    # These should be defined in the specific environment's default_config.sh file if needed.
    export ADDITIONAL_CONTAINER_OVERLAYS="${ADDITIONAL_CONTAINER_OVERLAYS:-""}"


    # Executables in the environment never symlinked to the launcher script.
    # These executables will always run on the host using its PATH, and not inside the 
    # Singularity container, even if they are present in the environment's bin directory.
    # Therefore, their executed version may differ from the environment's installed version.
    # Different executables should be separated by a comma
    # (e.g., `ssh,clear`)
    # These should be defined in the specific environment's default_config.sh file if needed.
    default_host_executables="ssh,clear,display,test"
    export HOST_EXECUTABLES="${HOST_EXECUTABLES:-$default_host_executables}"
    
fi

### Additional environment configuration (only if a deployment or an update of a module version is taking place)
if is_in_array "$CONFIG_TYPE" deploy update; then
    # Source the additional environment configuration
    additional_config_file="$default_scripts_dir/additional_config.sh"
    additional_env_config_file=$(
        get_overrides_or_defaults "$additional_config_file" \
        "No additional environment configuration script '${additional_config_file#$DEFAULTS_DIR/}' found in the repository's defaults or environment overrides."
    )
    source "$additional_env_config_file"
fi
