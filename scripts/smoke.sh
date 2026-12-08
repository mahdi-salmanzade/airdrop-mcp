#!/bin/sh
# Smoke test: MCP handshake, tool listing and a status call over stdio.
# Does not open the AirDrop panel and sends nothing.
set -e
BIN="${1:-.build/release/airdrop-mcp}"
{
  printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"0"}}}'
  printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  printf '%s\n' '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
  printf '%s\n' '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"airdrop_status","arguments":{}}}'
  sleep 1
} | "$BIN"
