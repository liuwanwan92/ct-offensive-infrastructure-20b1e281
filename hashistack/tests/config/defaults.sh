#!/usr/bin/env bash
# ============================================================================
# defaults.sh — Shared timeouts, polling intervals, ACL tokens, container names
# ============================================================================

# --- Timeouts (seconds) ---
TIMEOUT_CONSUL_READY=30
TIMEOUT_CLUSTER_JOIN=60
TIMEOUT_LEADER_ELECT=30
TIMEOUT_HTTP_CHECK=5
TIMEOUT_VAULT_READY=30
TIMEOUT_NOMAD_READY=60
TIMEOUT_TRAEFIK_READY=30
TIMEOUT_DNS_PROPAGATION=15
TIMEOUT_CONTAINER_START=30

# --- Polling intervals (seconds) ---
POLL_INTERVAL=2
POLL_INTERVAL_FAST=1

# --- ACL Tokens (must match master-token.json) ---
ACL_MASTER_TOKEN="D1A1A4BD-AAA9-4178-B517-5A5664DD7292"
ACL_AGENT_TOKEN="CD524DDA-1A52-2F09-4FD0-6C90674884A2"
ACL_REGISTRATOR_TOKEN="A9955E0C-8C96-4F60-8974-716B41B4C55B"

# --- Known container names ---
CONTAINERS_SERVER="consul_server registrator"
CONTAINERS_CLIENT="consul_client registrator"

# --- Consul data directory (on Docker host) ---
CONSUL_DATA_DIR="/docker/data/consul"

# --- Report output directory (overridable) ---
REPORT_DIR="${REPORT_DIR:-}"

# --- Gossip encryption key ---
GOSSIP_ENCRYPT_KEY="HM2a16fQ/u78/z7EPODJ/A=="

# --- Consul domain and datacenter ---
CONSUL_DC="${CONSUL_DC:-dc1}"
CONSUL_DOMAIN="${CONSUL_DOMAIN:-consul}"
