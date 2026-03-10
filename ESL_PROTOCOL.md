# FreeSWITCH Container Communication via ESL

This document describes how external services (call-manager, monitoring tools, admin scripts) communicate with the FreeSWITCH Docker container using the Event Socket Layer (ESL) protocol.

## Overview

The FreeSWITCH container exposes ESL on TCP port **8021**. ESL is a plain-text TCP protocol that accepts the same commands as `fs_cli`. The call-manager connects to this port to trigger outbound calls (`originate`), query status, and subscribe to events — no `fs_cli` binary needed on the caller side.

```
┌─────────────────┐         TCP:8021          ┌──────────────────────────┐
│  Call Manager    │ ──────────────────────── │  FreeSWITCH Container    │
│  (Node.js / Go) │    ESL Protocol           │  mod_event_socket        │
└─────────────────┘                           │  mod_agora               │
                                              │  mod_sofia               │
                                              │  Lua scripts             │
                                              └──────────────────────────┘
```

## Connection

### ESL Handshake

When a client connects to port 8021, FreeSWITCH sends an auth challenge. The client must authenticate before sending any commands.

```
Server: Content-Type: auth/request
Client: auth ClueCon

Server: Content-Type: command/reply
        Reply-Text: +OK accepted
```

If the password is wrong:
```
Server: Reply-Text: -ERR invalid
        Content-Type: text/disconnect-notice
        Disconnected, goodbye.
```

### Configuration

ESL is configured in `conf/event_socket.conf.xml`:

```xml
<configuration name="event_socket.conf" description="Socket Client">
  <settings>
    <param name="listen-ip" value="0.0.0.0"/>
    <param name="listen-port" value="8021"/>
    <param name="password" value="ClueCon"/>
    <param name="apply-inbound-acl" value="any_v4.auto"/>
  </settings>
</configuration>
```

**Production note**: Change the default password. In K8s, inject it via a Secret. Restrict network access with a NetworkPolicy limiting port 8021 to call-manager pods only.

## Commands

All commands follow the format:

```
api <command> <arguments>\n\n
```

The double newline (`\n\n`) terminates each command. Responses include a `Content-Type` and `Content-Length` header followed by the response body.

### 1. PSTN Outbound Call (Agora → PSTN)

This is the primary command the call-manager sends. It tells FreeSWITCH to dial a PSTN number and bridge the audio to an Agora channel via mod_agora.

```
api originate {origination_caller_id_number=<from>,ignore_early_media=true,agora_prompt=<prompt>,agora_token=<token>,agora_uid=<uid>,agora_channelId=<channelId>,timeout=<timeout>,dtmf=<dtmf>,webhook_url=<webhook_url>,appid=<appid>,sdk_options='<sdk_options>',audio_scenario=<audio_scenario>,agora_bridge_ip=<bridge_ip>,agora_bridge_port=<bridge_port>}sofia/external/sip:<to>@<sip_host> <to> XML pstn_outbound
```

#### Channel Variables

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `origination_caller_id_number` | Yes | — | Caller ID number shown to the callee |
| `agora_token` | Yes | — | Agora authentication token |
| `agora_uid` | Yes | — | Agora user ID for the bridge |
| `agora_channelId` | Yes | — | Agora channel name to join |
| `agora_prompt` | No | `"false"` | `false` = connect immediately, `beep` = play beep first, `lazy` = wait for any keypress |
| `timeout` | No | `3600` | Call timeout in seconds |
| `dtmf` | No | `""` | DTMF digits to send after answer (e.g., `1234#`) |
| `webhook_url` | No | `""` | URL for call lifecycle webhook events |
| `appid` | No | `""` | Application ID for tracking |
| `sdk_options` | No | `""` | Agora SDK options as URL-encoded JSON |
| `audio_scenario` | No | `""` | Agora audio scenario ID (`0`=DEFAULT, `8`=MEETING, `9`=AI_SERVER) |
| `agora_bridge_ip` | Yes* | — | IP of the external bridge process |
| `agora_bridge_port` | Yes* | — | UDP port of the external bridge process |
| `ignore_early_media` | — | `true` | Always set to true |
| `sip_auth_username` | No | — | SIP trunk authentication username |
| `sip_auth_password` | No | — | SIP trunk authentication password |
| `rtp_secure_media` | No | — | Set to `mandatory:AES_CM_128_HMAC_SHA1_80` for SRTP |
| `sip_invite_from_uri` | No | — | Override From header domain: `sip:<from>@<domain>` |

*`agora_bridge_ip` and `agora_bridge_port` are required in Docker/K8s mode (external bridge). If omitted, mod_agora falls back to legacy mode (spawns bridge via `system()`).

#### Dial String Format

```
sofia/external/sip:<destination_number>@<sip_trunk_host>[:port][;transport=tls]
```

- `sofia/external` — use the external SIP profile (port 5080)
- `sofia/external-tls-ipv4` — use TLS SIP profile (when `;transport=tls` is in the SIP host)

#### Example: Basic Outbound Call

```
api originate {origination_caller_id_number=+14155550100,ignore_early_media=true,agora_prompt=false,agora_token=007eJxTYGBg...,agora_uid=12345,agora_channelId=test-channel,timeout=3600,webhook_url=https://example.com/webhook,appid=myapp,agora_bridge_ip=127.0.0.1,agora_bridge_port=40001}sofia/external/sip:+14155551234@trunk.provider.com +14155551234 XML pstn_outbound
```

#### Example: With SIP Auth and DTMF

```
api originate {origination_caller_id_number=+14155550100,ignore_early_media=true,sip_auth_username=myuser,sip_auth_password=mypass,agora_prompt=false,agora_token=007eJxTYGBg...,agora_uid=12345,agora_channelId=test-channel,dtmf=1234#,agora_bridge_ip=127.0.0.1,agora_bridge_port=40001}sofia/external/sip:+14155551234@trunk.provider.com:5061;transport=tls +14155551234 XML pstn_outbound
```

#### Example: With SDK Options

```
api originate {origination_caller_id_number=+14155550100,ignore_early_media=true,agora_prompt=false,agora_token=007eJxTYGBg...,agora_uid=12345,agora_channelId=test-channel,sdk_options='%7B%22key%22%3A%22value%22%7D',audio_scenario=9,agora_bridge_ip=127.0.0.1,agora_bridge_port=40001}sofia/external/sip:+14155551234@trunk.provider.com +14155551234 XML pstn_outbound
```

Note: `sdk_options` must be URL-encoded to safely pass JSON through FreeSWITCH's channel variable parser.

### 2. SIP Outbound Call (Play WAV to SIP endpoint)

Dials a SIP endpoint and plays a WAV file. No Agora bridge involved.

```
api originate {origination_caller_id_number=<from>,ignore_early_media=true,wav=<wav_path>,loop=<true|false>,timeout=<timeout>,webhook_url=<webhook_url>,appid=<appid>}sofia/external/sip:<to>@<sip_host> <to> XML sip_outbound
```

| Variable | Required | Description |
|----------|----------|-------------|
| `wav` | Yes | Path to WAV file to play |
| `loop` | Yes | `true` to loop, `false` to play once |
| `timeout` | Yes | Max playback duration in seconds |

### 3. Status Check

```
api status
```

Response:
```
UP 0 years, 0 days, 1 hours, 23 minutes, 45 seconds
FreeSWITCH (Version 1.10.10 -release 64bit) is ready
5 session(s) since startup
2 session(s) - peak 3, last 5min 2
```

### 4. Active Calls

```
api show calls
```

### 5. Sofia (SIP) Status

```
api sofia status
```

### 6. Kill a Call

```
api uuid_kill <call-uuid>
```

### 7. Module Check

```
api module_exists mod_agora
```

Returns `true` or empty.

## Response Format

Every ESL response has this structure:

```
Content-Type: api/response
Content-Length: <N>

<response body>
```

For `originate`, a successful response looks like:
```
Content-Type: api/response
Content-Length: 40

+OK 4a5b6c7d-8e9f-0a1b-2c3d-4e5f6a7b8c9d
```

The UUID returned is the call's session ID. A failure looks like:
```
Content-Type: api/response
Content-Length: 30

-ERR SUBSCRIBER_ABSENT
```

Common error codes from originate:
| Error | Meaning |
|-------|---------|
| `+OK <uuid>` | Call placed successfully |
| `-ERR SUBSCRIBER_ABSENT` | Destination unreachable |
| `-ERR USER_BUSY` | Callee busy |
| `-ERR NO_ANSWER` | No answer within timeout |
| `-ERR NORMAL_TEMPORARY_FAILURE` | Trunk/network issue |
| `-ERR INVALID_NUMBER_FORMAT` | Bad destination number |

## Quick Testing

### With netcat

```bash
printf "auth ClueCon\n\napi status\n\n" | nc -w 3 localhost 8021
```

### With fs_cli inside the container

```bash
docker exec freeswitch-agora fs_cli -x "status"
docker exec freeswitch-agora fs_cli -x "sofia status"
```

### Originate test call via netcat

```bash
printf "auth ClueCon\n\napi originate {agora_token=test,agora_uid=1,agora_channelId=test,agora_bridge_ip=127.0.0.1,agora_bridge_port=40001,agora_prompt=false}sofia/external/sip:+14155551234@trunk.provider.com +14155551234 XML pstn_outbound\n\n" | nc -w 10 localhost 8021
```

## Client Library Integration

### Node.js (modesl)

```javascript
const esl = require('modesl');

const conn = new esl.Connection('freeswitch-service', 8021, 'ClueCon', () => {
  conn.api('originate', 
    '{origination_caller_id_number=+14155550100,ignore_early_media=true,' +
    'agora_prompt=false,agora_token=' + token + ',' +
    'agora_uid=' + uid + ',agora_channelId=' + channelId + ',' +
    'agora_bridge_ip=127.0.0.1,agora_bridge_port=40001}' +
    'sofia/external/sip:' + to + '@' + sipHost + ' ' + to + ' XML pstn_outbound',
    (res) => {
      const body = res.getBody();
      if (body.startsWith('+OK')) {
        const uuid = body.split(' ')[1];
        console.log('Call placed, uuid:', uuid);
      } else {
        console.error('Originate failed:', body);
      }
    }
  );
});

conn.on('error', (err) => {
  console.error('ESL connection error:', err);
});
```

### Go (raw TCP)

```go
package main

import (
    "bufio"
    "fmt"
    "net"
    "strings"
)

func eslCommand(conn net.Conn, cmd string) (string, error) {
    fmt.Fprintf(conn, "%s\n\n", cmd)
    reader := bufio.NewReader(conn)
    var body string
    for {
        line, err := reader.ReadString('\n')
        if err != nil {
            return body, err
        }
        line = strings.TrimSpace(line)
        if strings.HasPrefix(line, "Content-Length:") {
            // Read blank line then body
            reader.ReadString('\n')
            length := 0
            fmt.Sscanf(line, "Content-Length: %d", &length)
            buf := make([]byte, length)
            reader.Read(buf)
            return string(buf), nil
        }
        if strings.HasPrefix(line, "Reply-Text: -ERR") {
            return line, fmt.Errorf("auth failed")
        }
    }
}

func main() {
    conn, _ := net.Dial("tcp", "freeswitch-service:8021")
    defer conn.Close()

    // Read auth challenge
    reader := bufio.NewReader(conn)
    reader.ReadString('\n') // Content-Type: auth/request
    reader.ReadString('\n') // blank line

    // Authenticate
    resp, err := eslCommand(conn, "auth ClueCon")
    if err != nil {
        panic(err)
    }

    // Originate
    cmd := "api originate {agora_token=...,agora_uid=123,agora_channelId=test," +
        "agora_bridge_ip=127.0.0.1,agora_bridge_port=40001,agora_prompt=false}" +
        "sofia/external/sip:+14155551234@trunk.com +14155551234 XML pstn_outbound"
    resp, _ = eslCommand(conn, cmd)
    fmt.Println("Response:", resp)
}
```

### Python (raw socket)

```python
import socket

def esl_connect(host, port, password):
    sock = socket.create_connection((host, port), timeout=5)
    # Read auth challenge
    sock.recv(4096)
    # Authenticate
    sock.sendall(f"auth {password}\n\n".encode())
    resp = sock.recv(4096).decode()
    if "-ERR" in resp:
        raise Exception("Auth failed")
    return sock

def esl_api(sock, command):
    sock.sendall(f"api {command}\n\n".encode())
    data = b""
    while True:
        chunk = sock.recv(4096)
        data += chunk
        if b"\n\n" in data or not chunk:
            break
    return data.decode()

sock = esl_connect("localhost", 8021, "ClueCon")
print(esl_api(sock, "status"))
sock.close()
```

## K8s Deployment

### Service Definition

```yaml
apiVersion: v1
kind: Service
metadata:
  name: freeswitch-esl
spec:
  selector:
    app: freeswitch
  ports:
    - name: esl
      port: 8021
      targetPort: 8021
      protocol: TCP
    - name: sip-udp
      port: 5060
      targetPort: 5060
      protocol: UDP
    - name: sip-tcp
      port: 5060
      targetPort: 5060
      protocol: TCP
    - name: sip-ext-udp
      port: 5080
      targetPort: 5080
      protocol: UDP
  type: ClusterIP
```

### NetworkPolicy (restrict ESL access)

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: freeswitch-esl-access
spec:
  podSelector:
    matchLabels:
      app: freeswitch
  policyTypes:
    - Ingress
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: call-manager
      ports:
        - port: 8021
          protocol: TCP
    # SIP traffic from anywhere (or restrict to your SIP trunk IPs)
    - ports:
        - port: 5060
          protocol: UDP
        - port: 5080
          protocol: UDP
```

### ESL Password via Secret

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: freeswitch-esl
type: Opaque
stringData:
  password: "your-secure-password-here"
```

Mount into the FreeSWITCH pod and use an init container or entrypoint script to inject the password into `event_socket.conf.xml` before FreeSWITCH starts.

## Inbound Calls (PSTN → Agora)

Inbound calls do NOT use ESL. They arrive as SIP INVITEs from the trunk provider directly to FreeSWITCH's SIP port (5060/5080). The dialplan routes them to the appropriate Lua script (`pstn_inbound.lua`), which handles PIN lookup and mod_agora execution automatically.

For inbound calls to work, the SIP trunk provider must be configured to send INVITEs to the FreeSWITCH pod's IP (via a LoadBalancer Service or NodePort for external SIP traffic).

## Ports Summary

| Port | Protocol | Purpose | Exposed To |
|------|----------|---------|------------|
| 8021 | TCP | ESL (call control) | Call-manager pods only |
| 5060 | UDP/TCP | SIP signaling (internal profile) | SIP trunk / internal |
| 5080 | UDP/TCP | SIP signaling (external profile) | SIP trunk / external |
| 16384-32768 | UDP | RTP media | SIP trunk |
| 40000-50000 | UDP | mod_agora ↔ bridge audio | Bridge process (localhost or pod network) |
