# FreeSWITCH Sound Files

This directory contains audio files used by the SIP gateway.

## Files

- **beep.wav** - Standard beep tone (8kHz, mono)
- **beep2.wav** - Short beep tone
- **beep3.wav** - Alternative beep tone
- **beep_silent.wav** - Silent audio file (1 second of silence)
- **fs-prompt-inbound.wav** - Inbound call prompt
- **fs-prompt-outbound.wav** - Outbound call prompt
- **fs-pstn-outbound-goodbye.wav** - Goodbye message for outbound calls
- **goodbye.wav** - Standard goodbye message
- **retry.wav** - Retry prompt
- **ringing.pcm** - Ringing tone (PCM format)

## Using Silent Beep for Auto-PIN DIDs

The `beep_silent.wav` file is provided for auto-PIN DIDs where you don't want to play any intro sound.

### To disable beep for a specific auto-PIN DID:

1. Create the DID-specific directory:
   ```bash
   sudo mkdir -p /usr/local/freeswitch/sounds/agora/inbound/{DID_NUMBER}
   ```

2. Copy the silent beep file:
   ```bash
   sudo cp /home/ubuntu/sip-gateway/sounds/beep_silent.wav \
           /usr/local/freeswitch/sounds/agora/inbound/{DID_NUMBER}/beep.wav
   ```

3. Set permissions:
   ```bash
   sudo chown root:root /usr/local/freeswitch/sounds/agora/inbound/{DID_NUMBER}/beep.wav
   ```

### Example:

For auto-PIN DID `18566996342`, to make it connect silently without any beep:

```bash
sudo mkdir -p /usr/local/freeswitch/sounds/agora/inbound/18566996342
sudo cp /home/ubuntu/sip-gateway/sounds/beep_silent.wav \
        /usr/local/freeswitch/sounds/agora/inbound/18566996342/beep.wav
sudo chown root:root /usr/local/freeswitch/sounds/agora/inbound/18566996342/beep.wav
```

Now when someone calls `18566996342`, they will connect immediately to the Agora channel without hearing any beep.

## Custom Intro Messages

You can also create custom intro messages for specific DIDs:

1. Record your custom message as a WAV file (8kHz, mono, 16-bit recommended)
2. Name it `beep.wav`
3. Place it in `/usr/local/freeswitch/sounds/agora/inbound/{DID_NUMBER}/`

The system will play your custom message before connecting the caller to Agora.

## File Format Specifications

For compatibility, audio files should use:
- **Sample Rate**: 8000 Hz or 16000 Hz
- **Channels**: 1 (mono)
- **Bit Depth**: 16-bit PCM
- **Format**: WAV or PCM

## Deployment

These files are deployed to `/usr/local/freeswitch/sounds/agora/` during installation.
