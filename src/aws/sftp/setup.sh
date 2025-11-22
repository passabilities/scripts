#!/bin/bash

# AWS Transfer Family (SFTP) Setup Script
# Creates SFTP server with S3 backend, IAM roles, and user with SSH key authentication

set -e

# Get script directory (resolve symlinks)
SOURCE="${BASH_SOURCE[0]}"
while [ -h "$SOURCE" ]; do
    SCRIPT_DIR="$( cd -P "$( dirname "$SOURCE" )" >/dev/null 2>&1 && pwd )"
    SOURCE="$(readlink "$SOURCE")"
    [[ $SOURCE != /* ]] && SOURCE="$SCRIPT_DIR/$SOURCE"
done
SCRIPT_DIR="$( cd -P "$( dirname "$SOURCE" )" >/dev/null 2>&1 && pwd )"

# Calculate LIB_DIR based on actual script location
LIB_DIR="$(dirname "$(dirname "$SCRIPT_DIR")")/lib"

# Source libraries
source "${LIB_DIR}/prompts"
source "${LIB_DIR}/config-display"
source "${LIB_DIR}/config-prompt"

# Prompt for AWS configuration
prompt_aws_config "false" "setup"

# Display active configuration
display_config_summary

# Colors for output
SFTP_BOLD='\033[1m'
SFTP_DIM='\033[2m'
SFTP_CYAN='\033[36m'
SFTP_GREEN='\033[32m'
SFTP_YELLOW='\033[33m'
SFTP_RED='\033[31m'
SFTP_RESET='\033[0m'

# Function to check if S3 bucket exists
s3_bucket_exists() {
    local bucket_name=$1
    aws s3api head-bucket --bucket "$bucket_name" 2>/dev/null
    return $?
}

# Function to create S3 bucket
create_s3_bucket() {
    local bucket_name=$1
    local region=$2

    if s3_bucket_exists "$bucket_name"; then
        prompt_info "S3 bucket '$bucket_name' already exists"
        return 0
    fi

    prompt_info "Creating S3 bucket: $bucket_name"
    
    # Create bucket with Object Lock enabled and appropriate region configuration
    # Note: Object Lock can only be enabled during bucket creation
    # Note: Only us-east-1 doesn't require LocationConstraint; all other regions (including us-east-2) do
    if [ "$region" = "us-east-1" ]; then
        aws s3api create-bucket \
            --bucket "$bucket_name" \
            --region "$region" \
            --object-lock-enabled-for-bucket \
            --output text >/dev/null 2>&1
    else
        aws s3api create-bucket \
            --bucket "$bucket_name" \
            --region "$region" \
            --create-bucket-configuration LocationConstraint="$region" \
            --object-lock-enabled-for-bucket \
            --output text >/dev/null 2>&1
    fi

    if [ $? -eq 0 ]; then
        prompt_success "S3 bucket created: $bucket_name"
        
        # Enable versioning (required for Object Lock)
        prompt_info "Enabling versioning (required for Object Lock)..."
        aws s3api put-bucket-versioning \
            --bucket "$bucket_name" \
            --versioning-configuration Status=Enabled \
            --output text >/dev/null 2>&1
        
        # Configure Object Lock default retention
        # 100 years = 36500 days (100 * 365)
        prompt_info "Configuring Object Lock default retention (100 years, compliance mode)..."
        aws s3api put-object-lock-configuration \
            --bucket "$bucket_name" \
            --object-lock-configuration '{
                "ObjectLockEnabled": "Enabled",
                "Rule": {
                    "DefaultRetention": {
                        "Mode": "COMPLIANCE",
                        "Days": 36500
                    }
                }
            }' \
            --output text >/dev/null 2>&1
        
        if [ $? -eq 0 ]; then
            prompt_success "Object Lock configured: 100 years compliance mode"
        else
            prompt_warning "Failed to configure Object Lock (bucket created but Object Lock may not be fully configured)"
        fi
        
        # Block public access
        prompt_info "Blocking public access..."
        aws s3api put-public-access-block \
            --bucket "$bucket_name" \
            --public-access-block-configuration \
            "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true" \
            --output text >/dev/null 2>&1
        
        return 0
    else
        prompt_error "Failed to create S3 bucket: $bucket_name"
        return 1
    fi
}

# Function to create IAM role for Transfer Family
create_transfer_role() {
    local role_name=$1
    local bucket_arn=$2
    local project_name=${3:-}

    # Check if role already exists
    local existing_arn=$(aws iam get-role \
        --role-name "$role_name" \
        --query 'Role.Arn' \
        --output text 2>/dev/null)

    if [ -n "$existing_arn" ] && [ "$existing_arn" != "None" ]; then
        prompt_info "IAM role '$role_name' already exists"
        
        # Ensure PassRole policy is attached even if role exists
        local passrole_policy=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "iam:PassRole",
      "Resource": "${existing_arn}",
      "Condition": {
        "StringEquals": {
          "iam:PassedToService": "transfer.amazonaws.com"
        }
      }
    }
  ]
}
EOF
)
        
        aws iam put-role-policy \
            --role-name "$role_name" \
            --policy-name "TransferFamilyPassRole" \
            --policy-document "$passrole_policy" \
            --output text >/dev/null 2>&1
        
        if [ $? -eq 0 ]; then
            prompt_success "PassRole policy updated for existing role"
        fi
        
        echo "$existing_arn"
        return 0
    fi

    prompt_info "Creating IAM role: $role_name"

    # Create trust policy for Transfer Family
    local trust_policy=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Service": "transfer.amazonaws.com"
      },
      "Action": "sts:AssumeRole"
    }
  ]
}
EOF
)

    # Create role
    if [ -n "$project_name" ]; then
        aws iam create-role \
            --role-name "$role_name" \
            --assume-role-policy-document "$trust_policy" \
            --description "Service role for AWS Transfer Family to access S3" \
            --tags Key=Project,Value="$project_name" \
            --output text >/dev/null 2>&1
    else
        aws iam create-role \
            --role-name "$role_name" \
            --assume-role-policy-document "$trust_policy" \
            --description "Service role for AWS Transfer Family to access S3" \
            --output text >/dev/null 2>&1
    fi

    if [ $? -ne 0 ]; then
        prompt_error "Failed to create IAM role: $role_name"
        return 1
    fi

    # Create policy for S3 access
    local s3_policy=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "s3:PutObject",
        "s3:GetObject",
        "s3:ListBucket",
        "s3:PutObjectAcl"
      ],
      "Resource": [
        "${bucket_arn}/*", 
        "${bucket_arn}/" , 
        "${bucket_arn}"
      ]
    }
  ]
}
EOF
)

    # Attach S3 access policy to role
    aws iam put-role-policy \
        --role-name "$role_name" \
        --policy-name "TransferFamilyS3Access" \
        --policy-document "$s3_policy" \
        --output text >/dev/null 2>&1

    if [ $? -ne 0 ]; then
        prompt_error "Failed to attach S3 access policy to role: $role_name"
        return 1
    fi

    # Get role ARN for PassRole policy
    local role_arn=$(aws iam get-role \
        --role-name "$role_name" \
        --query 'Role.Arn' \
        --output text 2>/dev/null)

    if [ -z "$role_arn" ] || [ "$role_arn" = "None" ]; then
        prompt_error "Failed to get role ARN for PassRole policy"
        return 1
    fi

    # Create PassRole policy to allow the role to pass itself to Transfer Family
    local passrole_policy=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "iam:PassRole",
      "Resource": "${role_arn}",
      "Condition": {
        "StringEquals": {
          "iam:PassedToService": "transfer.amazonaws.com"
        }
      }
    }
  ]
}
EOF
)

    # Attach PassRole policy to role
    aws iam put-role-policy \
        --role-name "$role_name" \
        --policy-name "TransferFamilyPassRole" \
        --policy-document "$passrole_policy" \
        --output text >/dev/null 2>&1

    if [ $? -ne 0 ]; then
        prompt_warning "Failed to attach PassRole policy to role (may need to be added manually)"
    else
        prompt_success "PassRole policy attached to role"
    fi

    # Wait for IAM role propagation
    prompt_info "Waiting for IAM role to propagate..."
    sleep 10

    # Return role ARN
    echo "$role_arn"
}

# Function to generate SSH key pair
generate_ssh_key() {
    local key_name=$1
    local key_dir=$2

    # Create directory if it doesn't exist
    mkdir -p "$key_dir"

    local private_key_path="${key_dir}/${key_name}"
    local public_key_path="${key_dir}/${key_name}.pub"

    # Check if key already exists
    if [ -f "$private_key_path" ]; then
        prompt_warning "SSH key already exists: $private_key_path"
        if ! prompt_confirm USE_EXISTING_KEY "Use existing SSH key?" "yes"; then
            prompt_info "Generating new SSH key pair..."
            rm -f "$private_key_path" "$public_key_path"
        else
            # Read existing public key
            cat "$public_key_path"
            return 0
        fi
    fi

    prompt_info "Generating SSH key pair: $key_name"
    
    # Generate SSH key pair (2048-bit RSA)
    ssh-keygen -t rsa -b 2048 -f "$private_key_path" -N "" -C "aws-transfer-family-user" >/dev/null 2>&1

    if [ $? -eq 0 ]; then
        # Set appropriate permissions
        chmod 600 "$private_key_path"
        chmod 644 "$public_key_path"
        
        prompt_success "SSH key pair generated"
        prompt_info "Private key: $private_key_path"
        prompt_info "Public key: $public_key_path"
        
        # Return public key content
        cat "$public_key_path"
    else
        prompt_error "Failed to generate SSH key pair"
        return 1
    fi
}

# Function to create Transfer Family server
create_transfer_server() {
    local server_name=$1
    local role_arn=$2
    region=$3

    prompt_info "Creating Transfer Family server: $server_name"

    # Check if server already exists
    local existing_server=$(aws transfer list-servers \
        --region "$region" \
        --query "Servers[?Tags[?Key=='Name' && Value=='${server_name}']].ServerId" \
        --output text 2>/dev/null)

    if [ -n "$existing_server" ] && [ "$existing_server" != "None" ]; then
        prompt_info "Transfer Family server already exists: $existing_server"
        echo "$existing_server"
        return 0
    fi

    # Create server
    local server_id=$(aws transfer create-server \
        --region "$region" \
        --protocols SFTP \
        --identity-provider-type SERVICE_MANAGED \
        --endpoint-type PUBLIC \
        --tags Key=Name,Value="$server_name" \
        --query 'ServerId' \
        --output text 2>/dev/null)

    if [ -z "$server_id" ] || [ "$server_id" = "None" ]; then
        prompt_error "Failed to create Transfer Family server"
        return 1
    fi

    prompt_success "Transfer Family server created: $server_id"

    # Wait a moment for server to be ready
    sleep 5

    # Update server to use the IAM role
    prompt_info "Attaching IAM role to server..."
    aws transfer update-server \
        --server-id "$server_id" \
        --region "$region" \
        --role "$role_arn" \
        --output text >/dev/null 2>&1

    if [ $? -eq 0 ]; then
        prompt_success "IAM role attached to server"
    else
        prompt_warning "Failed to attach IAM role (you may need to do this manually)"
    fi

    echo "$server_id"
}

# Function to create Transfer Family user
create_transfer_user() {
    local server_id=$1
    local username=$2
    local public_key=$3
    local home_directory=$4
    local role_arn=$5
    local region=$6

    prompt_info "Creating Transfer Family user: $username"

    # Check if user already exists
    local existing_user=$(aws transfer describe-user \
        --server-id "$server_id" \
        --user-name "$username" \
        --region "$region" \
        --query 'User.UserName' \
        --output text 2>/dev/null)

    if [ -n "$existing_user" ] && [ "$existing_user" != "None" ]; then
        prompt_warning "User '$username' already exists. Updating SSH key..."
        
        # Delete existing SSH keys
        local existing_keys=$(aws transfer list-ssh-public-keys \
            --server-id "$server_id" \
            --user-name "$username" \
            --region "$region" \
            --query 'SshPublicKeys[*].SshPublicKeyId' \
            --output text 2>/dev/null)

        for key_id in $existing_keys; do
            aws transfer delete-ssh-public-key \
                --server-id "$server_id" \
                --user-name "$username" \
                --ssh-public-key-id "$key_id" \
                --region "$region" \
                --output text >/dev/null 2>&1
        done

        # Import new public key
        local key_id=$(echo "$public_key" | aws transfer import-ssh-public-key \
            --server-id "$server_id" \
            --user-name "$username" \
            --ssh-public-key-body file:///dev/stdin \
            --region "$region" \
            --query 'SshPublicKeyId' \
            --output text 2>/dev/null)

        if [ -n "$key_id" ] && [ "$key_id" != "None" ]; then
            prompt_success "SSH key updated for user: $username"
            return 0
        else
            prompt_error "Failed to update SSH key for user"
            return 1
        fi
    fi

    # Create user
    local user_result=$(aws transfer create-user \
        --server-id "$server_id" \
        --user-name "$username" \
        --region "$region" \
        --home-directory "$home_directory" \
        --home-directory-type PATH \
        --role "$role_arn" \
        --output json 2>/dev/null)

    if [ $? -ne 0 ]; then
        prompt_error "Failed to create Transfer Family user: $username"
        return 1
    fi

    prompt_success "User created: $username"

    # Import SSH public key
    prompt_info "Importing SSH public key..."
    local key_id=$(echo "$public_key" | aws transfer import-ssh-public-key \
        --server-id "$server_id" \
        --user-name "$username" \
        --ssh-public-key-body file:///dev/stdin \
        --region "$region" \
        --query 'SshPublicKeyId' \
        --output text 2>/dev/null)

    if [ -n "$key_id" ] && [ "$key_id" != "None" ]; then
        prompt_success "SSH public key imported"
        return 0
    else
        prompt_error "Failed to import SSH public key"
        return 1
    fi
}

# Main execution
main() {
    clear

    # Display header
    echo -e "${SFTP_BOLD}${SFTP_CYAN}"
    echo "╔═══════════════════════════════════════════════════════════════════════════╗"
    echo "║                                                                           ║"
    echo "║                  AWS Transfer Family (SFTP) Setup                         ║"
    echo "║                                                                           ║"
    echo "╚═══════════════════════════════════════════════════════════════════════════╝"
    echo -e "${SFTP_RESET}"
    echo ""

    # Step 1: S3 Bucket Configuration
    prompt_header "Step 1: S3 Bucket Configuration" "Configure the S3 bucket for SFTP storage"
    
    local bucket_name=""
    if [ -n "$PROJECT_NAME" ]; then
        local default_bucket="${PROJECT_NAME}-sftp-${ENVIRONMENT}"
    else
        local default_bucket="sftp-storage-$(date +%s)"
    fi

    if ! prompt_text BUCKET_NAME \
        "S3 bucket name" \
        "$default_bucket" \
        "^[a-z0-9][a-z0-9-]*[a-z0-9]$"; then
        prompt_error "Failed to read input. Exiting."
        exit 1
    fi

    bucket_name="$BUCKET_NAME"

    # Validate bucket name
    if [ ${#bucket_name} -lt 3 ] || [ ${#bucket_name} -gt 63 ]; then
        prompt_error "Bucket name must be between 3 and 63 characters"
        exit 1
    fi

    echo ""
    prompt_info "Creating S3 bucket: $bucket_name"
    if ! create_s3_bucket "$bucket_name" "$AWS_REGION"; then
        prompt_error "Failed to create S3 bucket. Exiting."
        exit 1
    fi

    local bucket_arn="arn:aws:s3:::${bucket_name}"
    echo ""

    # Step 2: IAM Role Configuration
    prompt_header "Step 2: IAM Role Configuration" "Create IAM role for Transfer Family to access S3"
    
    local role_name=""
    if [ -n "$PROJECT_NAME" ]; then
        local default_role="${PROJECT_NAME}-transfer-role-${ENVIRONMENT}"
    else
        local default_role="transfer-family-role-$(date +%s)"
    fi

    if ! prompt_text ROLE_NAME \
        "IAM role name" \
        "$default_role" \
        "^[a-zA-Z0-9+=,.@_-]+$"; then
        prompt_error "Failed to read input. Exiting."
        exit 1
    fi

    role_name="$ROLE_NAME"
    echo ""

    prompt_info "Creating IAM role: $role_name"
    local role_arn=$(create_transfer_role "$role_name" "$bucket_arn" "$PROJECT_NAME")
    
    if [ -z "$role_arn" ]; then
        prompt_error "Failed to create IAM role. Exiting."
        exit 1
    fi

    prompt_success "IAM role created: $role_arn"
    echo ""

    # Step 3: SSH Key Generation
    prompt_header "Step 3: SSH Key Generation" "Generate SSH key pair for user authentication"
    
    local key_name=""
    if [ -n "$PROJECT_NAME" ]; then
        local default_key="${PROJECT_NAME}-sftp-user-${ENVIRONMENT}"
    else
        local default_key="sftp-user-$(date +%s)"
    fi

    if ! prompt_text KEY_NAME \
        "SSH key name (without extension)" \
        "$default_key" \
        "^[a-zA-Z0-9_-]+$"; then
        prompt_error "Failed to read input. Exiting."
        exit 1
    fi

    key_name="$KEY_NAME"

    # Determine key directory
    local key_dir="${HOME}/.ssh/aws-transfer"
    if ! prompt_text KEY_DIR \
        "Directory to save SSH keys" \
        "$key_dir" \
        "^.*$"; then
        prompt_error "Failed to read input. Exiting."
        exit 1
    fi

    key_dir="$KEY_DIR"
    echo ""

    prompt_info "Generating SSH key pair..."
    local public_key=$(generate_ssh_key "$key_name" "$key_dir")
    
    if [ -z "$public_key" ]; then
        prompt_error "Failed to generate SSH key pair. Exiting."
        exit 1
    fi

    local private_key_path="${key_dir}/${key_name}"
    echo ""

    # Step 4: Transfer Family Server
    prompt_header "Step 4: Transfer Family Server" "Create AWS Transfer Family server"
    
    local server_name=""
    if [ -n "$PROJECT_NAME" ]; then
        local default_server="${PROJECT_NAME}-sftp-server-${ENVIRONMENT}"
    else
        local default_server="sftp-server-$(date +%s)"
    fi

    if ! prompt_text SERVER_NAME \
        "Server name (for tagging)" \
        "$default_server" \
        "^[a-zA-Z0-9_-]+$"; then
        prompt_error "Failed to read input. Exiting."
        exit 1
    fi

    server_name="$SERVER_NAME"
    echo ""

    prompt_info "Creating Transfer Family server..."
    local server_id=$(create_transfer_server "$server_name" "$role_arn" "$AWS_REGION")
    
    if [ -z "$server_id" ]; then
        prompt_error "Failed to create Transfer Family server. Exiting."
        exit 1
    fi

    # Get server endpoint
    local server_endpoint=$(aws transfer describe-server \
        --server-id "$server_id" \
        --region "$AWS_REGION" \
        --query 'Server.Endpoint' \
        --output text 2>/dev/null)

    prompt_success "Transfer Family server created"
    prompt_info "Server ID: $server_id"
    prompt_info "Server Endpoint: $server_endpoint"
    echo ""

    # Step 5: Transfer Family User
    prompt_header "Step 5: Transfer Family User" "Create SFTP user with SSH key authentication"
    
    local username=""
    if ! prompt_text USERNAME \
        "SFTP username" \
        "sftp-user" \
        "^[a-zA-Z0-9_-]+$"; then
        prompt_error "Failed to read input. Exiting."
        exit 1
    fi

    username="$USERNAME"

    # Home directory in S3 (default to user-specific folder)
    local home_directory="/${bucket_name}/${username}"
    if ! prompt_text HOME_DIRECTORY \
        "S3 home directory path" \
        "$home_directory" \
        "^/.*$"; then
        prompt_error "Failed to read input. Exiting."
        exit 1
    fi

    home_directory="$HOME_DIRECTORY"
    echo ""

    prompt_info "Creating Transfer Family user: $username"
    if ! create_transfer_user "$server_id" "$username" "$public_key" "$home_directory" "$role_arn" "$AWS_REGION"; then
        prompt_error "Failed to create Transfer Family user. Exiting."
        exit 1
    fi

    echo ""

    # Final Summary
    echo -e "${SFTP_BOLD}${SFTP_CYAN}"
    echo "╔═══════════════════════════════════════════════════════════════════════════╗"
    echo "║                                                                           ║"
    echo "║                         Setup Complete!                                   ║"
    echo "║                                                                           ║"
    echo "╚═══════════════════════════════════════════════════════════════════════════╝"
    echo -e "${SFTP_RESET}"
    echo ""

    echo -e "${SFTP_BOLD}Summary:${SFTP_RESET}"
    echo ""
    echo -e "  ${SFTP_CYAN}▸${SFTP_RESET} S3 Bucket:        ${SFTP_GREEN}${bucket_name}${SFTP_RESET}"
    echo -e "  ${SFTP_CYAN}▸${SFTP_RESET} IAM Role:         ${SFTP_GREEN}${role_name}${SFTP_RESET}"
    echo -e "  ${SFTP_CYAN}▸${SFTP_RESET} Server ID:        ${SFTP_GREEN}${server_id}${SFTP_RESET}"
    echo -e "  ${SFTP_CYAN}▸${SFTP_RESET} Server Endpoint:  ${SFTP_GREEN}${server_endpoint}${SFTP_RESET}"
    echo -e "  ${SFTP_CYAN}▸${SFTP_RESET} Username:         ${SFTP_GREEN}${username}${SFTP_RESET}"
    echo -e "  ${SFTP_CYAN}▸${SFTP_RESET} Home Directory:   ${SFTP_GREEN}${home_directory}${SFTP_RESET}"
    echo -e "  ${SFTP_CYAN}▸${SFTP_RESET} Private Key:      ${SFTP_GREEN}${private_key_path}${SFTP_RESET}"
    echo ""

    echo -e "${SFTP_BOLD}${SFTP_YELLOW}⚠  IMPORTANT: SFTP Client Configuration${SFTP_RESET}"
    echo ""
    echo -e "To connect to your SFTP server, use the following information:"
    echo ""
    echo -e "  ${SFTP_BOLD}Host:${SFTP_RESET}     ${SFTP_GREEN}${server_endpoint}${SFTP_RESET}"
    echo -e "  ${SFTP_BOLD}Port:${SFTP_RESET}     ${SFTP_GREEN}22${SFTP_RESET}"
    echo -e "  ${SFTP_BOLD}Username:${SFTP_RESET} ${SFTP_GREEN}${username}${SFTP_RESET}"
    echo -e "  ${SFTP_BOLD}Private Key:${SFTP_RESET} ${SFTP_GREEN}${private_key_path}${SFTP_RESET}"
    echo ""
    echo -e "${SFTP_DIM}Example SFTP command:${SFTP_RESET}"
    echo -e "  ${SFTP_DIM}sftp -i ${private_key_path} ${username}@${server_endpoint}${SFTP_RESET}"
    echo ""
    echo -e "${SFTP_DIM}Example scp command:${SFTP_RESET}"
    echo -e "  ${SFTP_DIM}scp -i ${private_key_path} file.txt ${username}@${server_endpoint}:/${SFTP_RESET}"
    echo ""
    echo -e "${SFTP_YELLOW}⚠${SFTP_RESET} ${SFTP_BOLD}Make sure to securely store the private key file!${SFTP_RESET}"
    echo -e "${SFTP_YELLOW}⚠${SFTP_RESET} ${SFTP_BOLD}The private key is required for all SFTP connections.${SFTP_RESET}"
    echo ""
}

# Run main
main

