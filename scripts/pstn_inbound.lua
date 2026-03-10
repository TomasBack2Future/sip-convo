package.path = package.path .. ";/usr/local/freeswitch/scripts/?.lua"

local json = require "json"
local config = require "config"

function replaceString(input, find, replace)
    return input:gsub(find, replace)
end

function execute_command(command)
    local handle = io.popen(command)
    local result = handle:read("*a")
    handle:close()
    return result
end

-- URL encode function to safely pass JSON with spaces to mod_agora
function url_encode(str)
    if not str then return "" end
    str = str:gsub("([^%w%-%.%_%~ ])", function(c)
        return string.format("%%%02X", string.byte(c))
    end)
    str = str:gsub(" ", "+")
    return str
end

-- Webhook function to post events
function post_webhook(event_type, data)
    -- Add common fields to all events
    data.event = event_type
    data.callid = session:get_uuid()
    data.timestamp = os.time()

    -- Encode as flat structure (all fields at top level)
    local json_data = json.encode(data)

    -- Log events to FreeSWITCH logs if enabled in config
    if config.webhook_event_logging then
        freeswitch.consoleLog("info", "Event [" .. event_type .. "]: " .. json_data)
    end

    -- Only send webhook if URL is provided
    local webhook_url = session:getVariable("webhook_url")
    if not webhook_url or webhook_url == "" then
        if config.webhook_event_logging then
            freeswitch.consoleLog("info", "No webhook_url configured, event logged only")
        end
        return  -- No webhook URL, just log
    end

    -- Escape single quotes in JSON for shell command
    json_data = json_data:gsub("'", "'\\''")

    local command = "curl -X POST '" .. webhook_url .. "' " ..
                   "--header 'Content-Type: application/json' " ..
                   "--data '" .. json_data .. "' " ..
                   "--connect-timeout 2 " ..
                   "--max-time 5 " ..
                   "> /dev/null 2>&1 &"

    -- Always log webhook POSTs (even if event logging disabled)
    freeswitch.consoleLog("info", "Webhook POST: " .. event_type .. " to " .. webhook_url)
    os.execute(command)
end

-- Hangup handler - guaranteed to fire on ANY hangup
function hangup_handler(s, status)
    freeswitch.consoleLog("info", "Hangup handler triggered")

    local hangup_cause = session:getVariable("hangup_cause") or "UNKNOWN"
    local duration = session:getVariable("duration") or "0"
    local billsec = session:getVariable("billsec") or "0"
    local sip_hangup_disposition = session:getVariable("sip_hangup_disposition") or ""

    -- Get values from session variables (may be empty if call never reached Agora)
    local agora_uid = session:getVariable("agora_uid") or ""
    local agora_channelId = session:getVariable("agora_channelId") or ""
    local destination_number = session:getVariable("destination_number") or ""
    local caller_id_number = session:getVariable("caller_id_number") or ""
    local appid = session:getVariable("appid") or ""

    post_webhook("call_hangup", {
        uid = agora_uid,
        channel = agora_channelId,
        to = destination_number,
        from = caller_id_number,
        direction = "inbound",
        hangup_cause = hangup_cause,
        duration = duration,
        billsec = billsec,
        sip_disposition = sip_hangup_disposition,
        appid = appid
    })
end

-- Modified before_call to post agora_bridge_start webhook
function before_call_with_webhook(agora_token, agora_uid, agora_channelId, number, from, to, appid, sdk_options)
    before_call(agora_token, agora_uid, agora_channelId, number)

    post_webhook("agora_bridge_start", {
        uid = agora_uid,
        channel = agora_channelId,
        to = to,
        from = from,
        direction = "inbound",
        appid = appid or "",
        sdk_options = sdk_options or ""
    })
end

function starts_with(str, start)
    return string.sub(str, 1, string.len(start)) == start
end

function split_string(inputstr, sep)
    local sep = sep or "%s" -- default to whitespace separator if none provided
    local fields = {}
    local pattern = string.format("([^%s]+)", sep)
    inputstr:gsub(pattern, function(c) fields[#fields + 1] = c end)
    return fields
end

-- DEPRECATED: No longer used (kept for reference)
-- function is_auto_pin_did(number)
--     return config.auto_pin_dids and config.auto_pin_dids[number] == true
-- end

-- Check if DID requires manual PIN entry
-- Returns true if number is in pin_required_dids table
function requires_manual_pin(number)
    return config.pin_required_dids and config.pin_required_dids[number] == true
end

function before_call(agora_token, agora_uid, agora_channelId, number)
    local callid = session:get_uuid()
    freeswitch.consoleLog("info", "callid 2 " ..callid);

    local command = "curl --connect-timeout 2 --max-time 5 --location '".. config.url .."' --header 'Authorization: Basic ".. config.token .."' --header 'Content-Type: application/json' --data '{\"action\" : \"start\",\"token\": \"" .. agora_token .. "\",\"uid\": \"" .. agora_uid .."\", \"channel\": \"" .. agora_channelId .."\",\"callid\": \"" .. callid .. "\",\"number\": \"" .. number .. "\"}'"
    freeswitch.consoleLog("info", "before_call Command  " ..command);
    local result = execute_command(command)
    freeswitch.consoleLog("info", "before_call result " ..result);
end

function after_call(agora_token, agora_uid, agora_channelId, number, from, to, appid)
    local callid = session:get_uuid()
    freeswitch.consoleLog("info", "callid 3 " ..callid);

    local command = "curl --connect-timeout 2 --max-time 5 --location '".. config.url .."' --header 'Authorization: Basic ".. config.token .."' --header 'Content-Type: application/json' --data '{\"action\" : \"end\",\"token\": \"" .. agora_token .. "\",\"uid\": \"" .. agora_uid .."\", \"channel\": \"" .. agora_channelId .."\",\"callid\": \"" .. callid .. "\",\"number\": \"" .. number .. "\"}'"
    freeswitch.consoleLog("info", "after_call Command  " ..command);
    local result = execute_command(command)
    freeswitch.consoleLog("info", "after_call result " ..result);

    post_webhook("agora_bridge_end", {
        uid = agora_uid,
        channel = agora_channelId,
        to = to,
        from = from,
        direction = "inbound",
        appid = appid or ""
    })
end

function file_exists(filename)
    local cmd = string.format("ls %s", filename)  -- For Unix-based systems
    -- local cmd = string.format("dir /B %s", filename)  -- For Windows

    local file = io.popen(cmd)
    local output = file:read("*a")
    file:close()

    return output ~= ""
end

function fetch_greeting(filename, caller_number)
    local full_filename = "".. config.fs_sounds_path .."/inbound/" .. caller_number .. "/" .. filename
    if file_exists(full_filename) then
        return full_filename
    end

    freeswitch.consoleLog("info", "file not exist in number path " ..full_filename);

    return "".. config.fs_sounds_path .."/inbound/default/" .. filename
end

-- Get caller and destination numbers
local caller_number = session:getVariable("destination_number")
local number = replaceString(caller_number, "+", "")

local caller_id = session:getVariable("caller_id_number") or ""
local cleaned_caller_id = replaceString(caller_id, "+", "")

freeswitch.consoleLog("info", "destination number " ..caller_number)
freeswitch.consoleLog("info", "destination number without + " ..number)
freeswitch.consoleLog("debug", "caller id " ..caller_id)
freeswitch.consoleLog("debug", "cleaned caller id " ..cleaned_caller_id)

local callid = session:get_uuid()
freeswitch.consoleLog("info", "callid 1 " ..callid);

-- Note: call_initiated event will be posted after PIN lookup succeeds
-- This ensures webhook_url is available and event reaches the webhook endpoint

-- Register hangup handler (no arguments - uses session variables)
session:setHangupHook("hangup_handler")

-- Read bridge connection variables for external bridge mode
-- Use "NONE" as placeholder when not set to preserve argument positions
-- (switch_separate_string skips consecutive spaces, so empty strings would break positional alignment)
local bridge_ip_raw = session:getVariable("agora_bridge_ip") or ""
local bridge_port_raw = session:getVariable("agora_bridge_port") or ""
local bridge_ip = bridge_ip_raw ~= "" and bridge_ip_raw or "NONE"
local bridge_port = bridge_port_raw ~= "" and bridge_port_raw or "NONE"

if bridge_ip_raw ~= "" and bridge_port_raw ~= "" then
    freeswitch.consoleLog("info", "External bridge mode: ip=" .. bridge_ip_raw .. " port=" .. bridge_port_raw)
else
    freeswitch.consoleLog("info", "Legacy bridge mode (no agora_bridge_ip/agora_bridge_port set)")
end

-- Handle direct_ numbers
if starts_with(number, "direct_") then
    local result = split_string(number, "_")

    freeswitch.consoleLog("info", "session execute started ");

    local token = result[2]
    local uid = result[3]
    local channel = result[4]

    freeswitch.consoleLog("info", "token " ..token);
    freeswitch.consoleLog("info", "uid " ..uid);
    freeswitch.consoleLog("info", "channel " ..channel);

    -- Set uid and channel as session variables for hangup handler
    session:setVariable("agora_uid", uid)
    session:setVariable("agora_channelId", channel)

    session:streamFile(fetch_greeting("beep.wav", number));

    -- Post call_initiated event (direct_ numbers have no PIN)
    post_webhook("call_initiated", {
        uid = uid,
        channel = channel,
        to = caller_number,
        from = caller_id,
        direction = "inbound",
        appid = "",
        pin = ""
    })

    before_call_with_webhook(token, uid, channel, number, caller_id, caller_number, "", "");
    -- Always pass both sdk_options and audio_scenario (use "NONE" placeholder for empty to maintain arg positions)
    session:execute("agora", bridge_ip .. " " .. bridge_port .. " " .. token .. " " .. uid .. " " .. channel .. " NONE NONE")
    after_call(token, uid, channel, number, caller_id, caller_number, "");

    freeswitch.consoleLog("info", "session execute done ");

    return
end

-- Handle lookup_ or pstn_ numbers
if starts_with(number, "lookup_") or starts_with(number, "pstn_") then
    local result = split_string(number, "_")

    freeswitch.consoleLog("info", "session execute started ");

    local lookup = "lookup";
    local pin = result[2]

    freeswitch.consoleLog("info", "result[1] " ..result[1]);
    freeswitch.consoleLog("info", "result[2] " ..result[2]);
    
    local command = "curl --connect-timeout 2 --max-time 5 --location '".. config.url .."' --header 'Authorization: Basic ".. config.token .."' --header 'Content-Type: application/json' --data '{\"action\" : \"lookup\",\"pin\": \"" .. pin .. "\",\"did\": \"" .. lookup .. "\",\"callerid\": \"" .. cleaned_caller_id .. "\"}'"
    freeswitch.consoleLog("info", "Command  " ..command);
    local result = execute_command(command)
    freeswitch.consoleLog("info", "result " ..result);

    local parsed_data = json.decode(result)
    if parsed_data then
        local token = parsed_data.token
        local uid = parsed_data.uid
        local channel = parsed_data.channel
        local webhook_url = parsed_data.webhook_url or ""
        local appid = parsed_data.appid or ""
        local sdk_options = parsed_data.sdk_options or ""
        local audio_scenario = parsed_data.audio_scenario or ""

        if token then
            freeswitch.consoleLog("info", "token " ..token);
            freeswitch.consoleLog("info", "uid " ..uid);
            freeswitch.consoleLog("info", "channel " ..channel);

            -- Set uid and channel as session variables for hangup handler
            session:setVariable("agora_uid", uid)
            session:setVariable("agora_channelId", channel)

            -- Set webhook_url as channel variable
            if webhook_url ~= "" then
                session:setVariable("webhook_url", webhook_url)
                freeswitch.consoleLog("info", "webhook_url set to " ..webhook_url);
            end

            -- Set appid as channel variable
            if appid ~= "" then
                session:setVariable("appid", appid)
                freeswitch.consoleLog("info", "appid set to " ..appid);
            end

            -- Log SDK options if present
            if sdk_options ~= "" then
                freeswitch.consoleLog("info", "SDK Options (original): " ..sdk_options);
            end

            -- Log audio scenario if present
            if audio_scenario ~= "" then
                freeswitch.consoleLog("info", "Audio Scenario: " ..audio_scenario);
            end

            -- URL-encode sdk_options to safely pass JSON to mod_agora (will decode there)
            local sdk_options_encoded = sdk_options ~= "" and url_encode(sdk_options) or ""

            session:streamFile(fetch_greeting("beep.wav", number));

            -- Post call_initiated event (lookup_/pstn_ numbers with PIN from URL)
            post_webhook("call_initiated", {
                uid = uid,
                channel = channel,
                to = caller_number,
                from = caller_id,
                direction = "inbound",
                appid = appid or "",
                pin = pin
            })

            before_call_with_webhook(token, uid, channel, number, caller_id, caller_number, appid, sdk_options);
            -- Always pass both sdk_options and audio_scenario (use "NONE" placeholder for empty to maintain arg positions)
            local sdk_arg = sdk_options_encoded ~= "" and sdk_options_encoded or "NONE"
            local audio_arg = audio_scenario ~= "" and audio_scenario or "NONE"
            session:execute("agora", bridge_ip .. " " .. bridge_port .. " " .. token .. " " .. uid .. " " .. channel .. " " .. sdk_arg .. " " .. audio_arg)
            after_call(token, uid, channel, number, caller_id, caller_number, appid);

            freeswitch.consoleLog("info", "session execute done ");
            
            return
        else
            session:streamFile(fetch_greeting("goodbye.wav", lookup))
        end
    else 
        session:streamFile(fetch_greeting("goodbye.wav", lookup))
    end

    freeswitch.consoleLog("info", "session execute done ");

    return
end

-- NEW LOGIC: Auto-PIN is now the DEFAULT for all DIDs not in pin_required_dids
-- Only DIDs in config.pin_required_dids will prompt for manual PIN entry
if not requires_manual_pin(number) then
    freeswitch.consoleLog("info", "Auto-PIN (default) for DID: " .. number);
    
    local pin_value = "0000"

    local command = "curl --connect-timeout 2 --max-time 5 --location '".. config.url .."' --header 'Authorization: Basic ".. config.token .."' --header 'Content-Type: application/json' --data '{\"action\" : \"lookup\",\"pin\": \"" .. pin_value .. "\",\"did\": \"" .. number .. "\",\"callerid\": \"" .. cleaned_caller_id .. "\"}'"
    freeswitch.consoleLog("info", "Auto-PIN (default) Command: " ..command);
    local result = execute_command(command)
    freeswitch.consoleLog("info", "Auto-PIN (default) result: " ..result);

    local parsed_data = json.decode(result)
    if parsed_data then
        local token = parsed_data.token
        local uid = parsed_data.uid
        local channel = parsed_data.channel
        local webhook_url = parsed_data.webhook_url or ""
        local appid = parsed_data.appid or ""
        local sdk_options = parsed_data.sdk_options or ""
        local audio_scenario = parsed_data.audio_scenario or ""

        if token then
            freeswitch.consoleLog("info", "Auto-PIN (default) token: " ..token);
            freeswitch.consoleLog("info", "Auto-PIN (default) uid: " ..uid);
            freeswitch.consoleLog("info", "Auto-PIN (default) channel: " ..channel);

            -- Set uid and channel as session variables for hangup handler
            session:setVariable("agora_uid", uid)
            session:setVariable("agora_channelId", channel)

            -- Set webhook_url as channel variable
            if webhook_url ~= "" then
                session:setVariable("webhook_url", webhook_url)
                freeswitch.consoleLog("info", "Auto-PIN (default) webhook_url set to " ..webhook_url);
            end

            -- Set appid as channel variable
            if appid ~= "" then
                session:setVariable("appid", appid)
                freeswitch.consoleLog("info", "Auto-PIN (default) appid set to " ..appid);
            end

            -- Log SDK options if present
            if sdk_options ~= "" then
                freeswitch.consoleLog("info", "Auto-PIN (default) SDK Options (original): " ..sdk_options);
            end

            -- Log audio scenario if present
            if audio_scenario ~= "" then
                freeswitch.consoleLog("info", "Auto-PIN (default) Audio Scenario: " ..audio_scenario);
            end

            -- URL-encode sdk_options to safely pass JSON to mod_agora (will decode there)
            local sdk_options_encoded = sdk_options ~= "" and url_encode(sdk_options) or ""

            -- IMPORTANT: Always play beep.wav before connecting for auto-PIN (default) DIDs
            -- This allows for custom intro messages or can be left silent if needed
            -- DO NOT remove this - it provides flexibility for per-DID customization
            session:streamFile(fetch_greeting("beep.wav", number));

            -- Post call_initiated event (auto-PIN default with PIN = "0000")
            post_webhook("call_initiated", {
                uid = uid,
                channel = channel,
                to = caller_number,
                from = caller_id,
                direction = "inbound",
                appid = appid or "",
                pin = pin_value
            })

            before_call_with_webhook(token, uid, channel, pin_value.."did"..number, caller_id, caller_number, appid, sdk_options);
            -- Always pass both sdk_options and audio_scenario (use "NONE" placeholder for empty to maintain arg positions)
            local sdk_arg = sdk_options_encoded ~= "" and sdk_options_encoded or "NONE"
            local audio_arg = audio_scenario ~= "" and audio_scenario or "NONE"
            session:execute("agora", bridge_ip .. " " .. bridge_port .. " " .. token .. " " .. uid .. " " .. channel .. " " .. sdk_arg .. " " .. audio_arg)
            after_call(token, uid, channel, pin_value.."did"..number, caller_id, caller_number, appid);

            freeswitch.consoleLog("info", "Auto-PIN (default) session execute done");

            return
        else
            freeswitch.consoleLog("info", "Auto-PIN (default) lookup failed - no token returned");
            session:streamFile(fetch_greeting("goodbye.wav", number))
            return
        end
    else
        freeswitch.consoleLog("info", "Auto-PIN (default) lookup failed - invalid response");
        session:streamFile(fetch_greeting("goodbye.wav", number))
        return
    end
end

-- Manual PIN entry for DIDs in pin_required_dids (or any DID not handled above)
local digits = session:playAndGetDigits(2, 10, 1, 10000, "#", fetch_greeting("fs-prompt-inbound.wav", number), "", "")
local is_pin_success = false

for i = 1, 3 do
    -- Check if digits were collected
    if digits then
        -- Digits were collected
        freeswitch.consoleLog("info", "Digits entered: " .. digits)

        local command = "curl --connect-timeout 2 --max-time 5 --location '".. config.url .."' --header 'Authorization: Basic ".. config.token .."' --header 'Content-Type: application/json' --data '{\"action\" : \"lookup\",\"pin\": \"" .. digits .. "\",\"did\": \"" .. number .. "\",\"callerid\": \"" .. cleaned_caller_id .. "\"}'"
        freeswitch.consoleLog("info", "Command  " ..command);
        local result = execute_command(command)
        freeswitch.consoleLog("info", "result " ..result);

        freeswitch.consoleLog("info", "i " ..i);

        local parsed_data = json.decode(result)
        if parsed_data then
            local token = parsed_data.token
            local uid = parsed_data.uid
            local channel = parsed_data.channel
            local webhook_url = parsed_data.webhook_url or ""
            local appid = parsed_data.appid or ""
            local sdk_options = parsed_data.sdk_options or ""
            local audio_scenario = parsed_data.audio_scenario or ""

            if token then
                freeswitch.consoleLog("info", "token " ..token);
                freeswitch.consoleLog("info", "uid " ..uid);
                freeswitch.consoleLog("info", "channel " ..channel);

                -- Set uid and channel as session variables for hangup handler
                session:setVariable("agora_uid", uid)
                session:setVariable("agora_channelId", channel)

                -- Set webhook_url as channel variable
                if webhook_url ~= "" then
                    session:setVariable("webhook_url", webhook_url)
                    freeswitch.consoleLog("info", "webhook_url set to " ..webhook_url);
                end

                -- Set appid as channel variable
                if appid ~= "" then
                    session:setVariable("appid", appid)
                    freeswitch.consoleLog("info", "appid set to " ..appid);
                end

                -- Log SDK options if present
                if sdk_options ~= "" then
                    freeswitch.consoleLog("info", "SDK Options (original): " ..sdk_options);
                end

                -- Log audio scenario if present
                if audio_scenario ~= "" then
                    freeswitch.consoleLog("info", "Audio Scenario: " ..audio_scenario);
                end

                -- URL-encode sdk_options to safely pass JSON to mod_agora (will decode there)
                local sdk_options_encoded = sdk_options ~= "" and url_encode(sdk_options) or ""

                session:streamFile(fetch_greeting("beep.wav", number));

                -- Post call_initiated event (user-entered PIN)
                post_webhook("call_initiated", {
                    uid = uid,
                    channel = channel,
                    to = caller_number,
                    from = caller_id,
                    direction = "inbound",
                    appid = appid or "",
                    pin = digits
                })

                before_call_with_webhook(token, uid, channel, digits.."did"..number, caller_id, caller_number, appid, sdk_options);
                -- Always pass both sdk_options and audio_scenario (use "NONE" placeholder for empty to maintain arg positions)
                local sdk_arg = sdk_options_encoded ~= "" and sdk_options_encoded or "NONE"
                local audio_arg = audio_scenario ~= "" and audio_scenario or "NONE"
                session:execute("agora", bridge_ip .. " " .. bridge_port .. " " .. token .. " " .. uid .. " " .. channel .. " " .. sdk_arg .. " " .. audio_arg)
                after_call(token, uid, channel, digits.."did"..number, caller_id, caller_number, appid);

                freeswitch.consoleLog("info", "session execute done ");
                
                return
            else
                if i == 3 then 
                    session:streamFile(fetch_greeting("goodbye.wav", number))
                    return
                else
                    digits = session:playAndGetDigits(2, 10, 1, 10000, "#", fetch_greeting("retry.wav", number), "", "")
                end 
            end
        else 
            digits = session:playAndGetDigits(2, 10, 1, 10000, "#", "retry.wav", "", "")
        end
    else
        -- No digits were collected
        freeswitch.consoleLog("info", "No digits entered")
    end
end
