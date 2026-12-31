package org.fossasia.badgemagic;

import android.annotation.SuppressLint;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.hardware.usb.UsbConstants;
import android.hardware.usb.UsbDevice;
import android.hardware.usb.UsbDeviceConnection;
import android.hardware.usb.UsbEndpoint;
import android.hardware.usb.UsbInterface;
import android.hardware.usb.UsbManager;
import android.os.Bundle;
import android.os.Build;
import androidx.annotation.NonNull;
import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodChannel;
import java.util.HashMap;
import java.util.Map;

public class MainActivity extends FlutterActivity {
    private static final String CHANNEL = "org.fossasia.badgemagic/wch_isp";
    private static final String ACTION_USB_PERMISSION = "org.fossasia.badgemagic.USB_PERMISSION";
    private static final String ACTION_USB_MIDI_PERMISSION = "org.fossasia.badgemagic.USB_MIDI_PERMISSION";
    private static final String MIDI_CHANNEL = "org.fossasia.badgemagic/usb_midi";

    private MethodChannel.Result pendingPermissionResult = null;
    private MethodChannel.Result pendingMidiPermissionResult = null;
    private byte[] pendingMidiRequest = null;
    private int pendingMidiSource = 0;
    private int pendingMidiPermissionNonce = 0;
    private int midiPermissionNonce = 0;
    private int midiToken = 0;

    private final BroadcastReceiver usbReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            String action = intent.getAction();
            if (UsbManager.ACTION_USB_DEVICE_DETACHED.equals(action)) {
                UsbDevice detached = intent.getParcelableExtra(UsbManager.EXTRA_DEVICE);
                if (detached != null && pendingMidiPermissionResult != null
                        && detached.getDeviceName().hashCode() == pendingMidiSource) {
                    MethodChannel.Result midiResult = pendingMidiPermissionResult;
                    clearPendingMidiPermission();
                    midiResult.error("DEVICE_DISCONNECTED", "The USB badge disconnected before permission completed.", null);
                }
            } else if (ACTION_USB_PERMISSION.equals(action) || ACTION_USB_MIDI_PERMISSION.equals(action)) {
                synchronized (this) {
                    UsbDevice device = intent.getParcelableExtra(UsbManager.EXTRA_DEVICE);
                    boolean granted = intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false);

                    if (ACTION_USB_MIDI_PERMISSION.equals(action)) {
                        int nonce = intent.getIntExtra("permission_nonce", 0);
                        if (nonce == 0 || nonce != pendingMidiPermissionNonce) return;
                        MethodChannel.Result midiResult = pendingMidiPermissionResult;
                        byte[] request = pendingMidiRequest;
                        int source = pendingMidiSource;
                        clearPendingMidiPermission();
                        if (!granted || device == null || device.getDeviceName().hashCode() != source) {
                            if (midiResult != null) midiResult.error("PERMISSION_DENIED", "USB permission was denied.", null);
                        } else if (midiResult != null && request != null) {
                            runMidiRequest((UsbManager) getSystemService(Context.USB_SERVICE), device, request, midiResult);
                        }
                    } else if (pendingPermissionResult != null) {
                        pendingPermissionResult.success(granted && device != null);
                        pendingPermissionResult = null;
                    }
                }
            }
        }
    };

    @SuppressLint("UnspecifiedRegisterReceiverFlag")
    @Override
    public void configureFlutterEngine(@NonNull FlutterEngine flutterEngine) {
        super.configureFlutterEngine(flutterEngine);

        IntentFilter filter = new IntentFilter(ACTION_USB_PERMISSION);
        filter.addAction(ACTION_USB_MIDI_PERMISSION);
        filter.addAction(UsbManager.ACTION_USB_DEVICE_DETACHED);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(usbReceiver, filter, Context.RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(usbReceiver, filter);
        }

        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), MIDI_CHANNEL)
                .setMethodCallHandler((call, result) -> {
                    UsbManager manager = (UsbManager) getSystemService(Context.USB_SERVICE);
                    if ("devices".equals(call.method)) {
                        java.util.List<Map<String, Object>> devices = new java.util.ArrayList<>();
                        for (UsbDevice device : findBadgeDevices(manager)) {
                            Map<String, Object> entry = new HashMap<>();
                            entry.put("source", device.getDeviceName().hashCode());
                            entry.put("destination", device.getDeviceName().hashCode());
                            devices.add(entry);
                        }
                        result.success(devices);
                    } else if ("request".equals(call.method)) {
                        Integer source = call.argument("source");
                        byte[] bytes = call.argument("bytes");
                        UsbDevice device = source == null ? null : findBadgeDevice(manager, source);
                        if (device == null || bytes == null || bytes.length == 0) {
                            result.error("DEVICE_NOT_FOUND", "USB badge is not connected.", null);
                        } else if (manager.hasPermission(device)) {
                            runMidiRequest(manager, device, bytes, result);
                        } else if (pendingMidiPermissionResult != null) {
                            result.error("BUSY", "Another USB permission request is pending.", null);
                        } else {
                            int nonce = ++midiPermissionNonce;
                            if (nonce == 0) nonce = ++midiPermissionNonce;
                            pendingMidiPermissionResult = result;
                            pendingMidiRequest = bytes;
                            pendingMidiSource = source;
                            pendingMidiPermissionNonce = nonce;
                            Intent intent = new Intent(ACTION_USB_MIDI_PERMISSION)
                                    .setPackage(getPackageName())
                                    .putExtra("permission_nonce", nonce);
                            int flags = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S ? PendingIntent.FLAG_MUTABLE : 0;
                            PendingIntent permissionIntent = PendingIntent.getBroadcast(this, nonce, intent, flags);
                            manager.requestPermission(device, permissionIntent);
                        }
                    } else {
                        result.notImplemented();
                    }
                });

        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), CHANNEL)
                .setMethodCallHandler((call, result) -> {
                    UsbManager usbManager = (UsbManager) getSystemService(Context.USB_SERVICE);

                    if (call.method.equals("getIspDevice")) {
                        UsbDevice device = findWchDevice(usbManager);
                        if (device != null) {
                            Map<String, Object> map = new HashMap<>();
                            map.put("vid", device.getVendorId());
                            map.put("pid", device.getProductId());
                            map.put("hasPermission", usbManager.hasPermission(device));
                            result.success(map);
                        } else {
                            result.success(null);
                        }
                    } else if (call.method.equals("requestUsbPermission")) {
                        UsbDevice device = findWchDevice(usbManager);
                        if (device == null) {
                            result.error("DEVICE_NOT_FOUND", "Badge not found", null);
                            return;
                        }

                        if (usbManager.hasPermission(device)) {
                            result.success(true);
                            return;
                        }

                        pendingPermissionResult = result;

                        Intent intent = new Intent(ACTION_USB_PERMISSION);
                        intent.setPackage(getPackageName());

                        int flags = (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) ? PendingIntent.FLAG_MUTABLE : 0;
                        PendingIntent permissionIntent = PendingIntent.getBroadcast(this, 0, intent, flags);
                        usbManager.requestPermission(device, permissionIntent);
                    } else if (call.method.equals("flashFirmware")) {
                        byte[] firmwareBytes = call.argument("firmware");
                        if (firmwareBytes == null) {
                            result.error("INVALID_ARGS", "Missing firmware data", null);
                            return;
                        }

                        UsbDevice device = findWchDevice(usbManager);
                        if (device == null) {
                            result.error("DEVICE_NOT_FOUND", "Badge not found", null);
                            return;
                        }

                        if (!usbManager.hasPermission(device)) {
                            result.error("PERMISSION_DENIED", "USB permission denied", null);
                            return;
                        }

                        new Thread(() -> {
                            try {
                                executeWchFlash(usbManager, device, firmwareBytes);
                                runOnUiThread(() -> result.success(true));
                            } catch (Exception e) {
                                runOnUiThread(() -> result.error("FLASH_ERROR", e.getMessage(), null));
                            }
                        }).start();
                    } else {
                        result.notImplemented();
                    }
                });
    }

    @Override
    protected void onDestroy() {
        super.onDestroy();
        try {
            unregisterReceiver(usbReceiver);
        } catch (Exception ignored) {}
    }

    private java.util.List<UsbDevice> findBadgeDevices(UsbManager manager) {
        java.util.List<UsbDevice> devices = new java.util.ArrayList<>();
        if (manager == null) return devices;
        for (UsbDevice device : manager.getDeviceList().values()) {
            if (device.getVendorId() == 0x0416 && device.getProductId() == 0x5020 && findMidiInterface(device) != null) {
                devices.add(device);
            }
        }
        return devices;
    }

    private UsbDevice findBadgeDevice(UsbManager manager, int source) {
        for (UsbDevice device : findBadgeDevices(manager)) {
            if (device.getDeviceName().hashCode() == source) return device;
        }
        return null;
    }

    private UsbInterface findMidiInterface(UsbDevice device) {
        for (int i = 0; i < device.getInterfaceCount(); i++) {
            UsbInterface intf = device.getInterface(i);
            if (intf.getId() == 3 && intf.getEndpointCount() >= 2) return intf;
        }
        return null;
    }

    private void runMidiRequest(UsbManager manager, UsbDevice device, byte[] request, MethodChannel.Result result) {
        new Thread(() -> {
            UsbDeviceConnection connection = manager.openDevice(device);
            if (connection == null) {
                runOnUiThread(() -> result.error("OPEN_FAILED", "Could not open the USB badge.", null));
                return;
            }
            UsbInterface intf = findMidiInterface(device);
            try {
                if (intf == null || !connection.claimInterface(intf, true)) throw new Exception("USB MIDI interface unavailable.");
                UsbEndpoint out = null, in = null;
                for (int i = 0; i < intf.getEndpointCount(); i++) {
                    UsbEndpoint endpoint = intf.getEndpoint(i);
                    if (endpoint.getType() != UsbConstants.USB_ENDPOINT_XFER_BULK) continue;
                    if (endpoint.getDirection() == UsbConstants.USB_DIR_OUT) out = endpoint;
                    else if (endpoint.getDirection() == UsbConstants.USB_DIR_IN) in = endpoint;
                }
                if (out == null || in == null) throw new Exception("USB MIDI bulk endpoints unavailable.");
                int token = nextMidiToken();
                byte[] tag = new byte[]{(byte) token, (byte) (token >> 8), (byte) (token >> 16), (byte) (token >> 24)};
                byte[] body = new byte[tag.length + request.length + 1];
                System.arraycopy(tag, 0, body, 0, tag.length);
                System.arraycopy(request, 0, body, tag.length, request.length);
                body[body.length - 1] = (byte) badgeChecksum(body, body.length - 1);
                byte[] message = encodeBadgeSysex(body);
                byte[] midiPackets = packetizeUsbMidi(message);
                int sent = connection.bulkTransfer(out, midiPackets, midiPackets.length, 1500);
                if (sent != midiPackets.length) throw new Exception("USB MIDI request was not fully sent.");
                byte[] packet = new byte[64];
                java.io.ByteArrayOutputStream sysex = new java.io.ByteArrayOutputStream();
                long deadline = System.currentTimeMillis() + (request[0] == 4 ? 20000 : 8000);
                byte[] decoded = null;
                while (System.currentTimeMillis() < deadline) {
                    int received = connection.bulkTransfer(in, packet, packet.length, 500);
                    if (received <= 0) continue;
                    for (int offset = 0; offset + 3 < received; offset += 4) {
                        int cin = packet[offset] & 0x0f;
                        int count = cin == 4 ? 3 : cin >= 5 && cin <= 7 ? cin - 4 : 0;
                        for (int b = 0; b < count; b++) {
                            int value = packet[offset + 1 + b] & 0xff;
                            if (value == 0xf0) sysex.reset();
                            if (sysex.size() < 64) sysex.write(value);
                            if (value == 0xf7) {
                                decoded = decodeBadgeReply(sysex.toByteArray(), request, tag);
                                if (decoded != null) break;
                            }
                        }
                        if (decoded != null) break;
                    }
                    if (decoded != null) break;
                }
                if (decoded == null) throw new Exception("The badge did not acknowledge the USB MIDI request.");
                byte[] reply = decoded;
                runOnUiThread(() -> result.success(reply));
            } catch (Exception error) {
                runOnUiThread(() -> result.error("MIDI_ERROR", error.getMessage(), null));
            } finally {
                if (intf != null) connection.releaseInterface(intf);
                connection.close();
            }
        }).start();
    }

    private synchronized int nextMidiToken() {
        midiToken++;
        return midiToken;
    }

    private void clearPendingMidiPermission() {
        pendingMidiPermissionResult = null;
        pendingMidiRequest = null;
        pendingMidiSource = 0;
        pendingMidiPermissionNonce = 0;
    }

    private byte[] encodeBadgeSysex(byte[] body) {
        java.io.ByteArrayOutputStream message = new java.io.ByteArrayOutputStream();
        message.write(0xf0);
        message.write(0x7d);
        message.write(0x42);
        message.write(0x4d);
        message.write(1);
        for (int start = 0; start < body.length; start += 7) {
            int end = Math.min(start + 7, body.length);
            int mask = 0;
            for (int i = start; i < end; i++) mask |= ((body[i] >> 7) & 1) << (i - start);
            message.write(mask);
            for (int i = start; i < end; i++) message.write(body[i] & 0x7f);
        }
        message.write(0xf7);
        return message.toByteArray();
    }

    private byte[] packetizeUsbMidi(byte[] message) {
        java.io.ByteArrayOutputStream packets = new java.io.ByteArrayOutputStream();
        for (int offset = 0; offset < message.length;) {
            int remaining = message.length - offset;
            boolean ending = remaining <= 3;
            int count = ending ? remaining : 3;
            int cin = ending ? 4 + count : 4;
            packets.write(cin);
            for (int i = 0; i < 3; i++) packets.write(i < count ? message[offset + i] : 0);
            offset += count;
        }
        return packets.toByteArray();
    }

    private int badgeChecksum(byte[] bytes, int length) {
        int crc = 0;
        for (int i = 0; i < length; i++) {
            crc ^= bytes[i] & 0xff;
            for (int bit = 0; bit < 8; bit++) crc = ((crc << 1) ^ ((crc & 0x80) == 0 ? 0 : 7)) & 0xff;
        }
        return crc;
    }

    private byte[] decodeBadgeReply(byte[] packet, byte[] request, byte[] expectedTag) {
        byte[] header = new byte[]{(byte) 0xf0, 0x7d, 0x42, 0x4d, 1};
        if (packet.length < header.length + 2) return null;
        for (int i = 0; i < header.length; i++) if (packet[i] != header[i]) return null;
        java.io.ByteArrayOutputStream body = new java.io.ByteArrayOutputStream();
        for (int start = header.length; start < packet.length - 1; start += 8) {
            int mask = packet[start] & 0xff;
            for (int i = start + 1; i < Math.min(start + 8, packet.length - 1); i++) {
                body.write((packet[i] & 0x7f) | (((mask >> (i - start - 1)) & 1) << 7));
            }
        }
        byte[] bytes = body.toByteArray();
        if (bytes.length < 7 || !java.util.Arrays.equals(java.util.Arrays.copyOfRange(bytes, 0, 4), expectedTag)
                || bytes[4] != request[0] || badgeChecksum(bytes, bytes.length - 1) != (bytes[bytes.length - 1] & 0xff)) return null;
        return java.util.Arrays.copyOfRange(bytes, 4, bytes.length - 1);
    }

    private UsbDevice findWchDevice(UsbManager usbManager) {
        if (usbManager == null) return null;
        for (UsbDevice device : usbManager.getDeviceList().values()) {
            int vid = device.getVendorId();
            int pid = device.getProductId();
            if ((vid == 0x4348 && pid == 0x55E0) || (vid == 0x1A86 && pid == 0x55E0) || (vid == 0x1A86 && pid == 0xFE10)) {
                return device;
            }
        }
        return null;
    }

    private void executeWchFlash(UsbManager usbManager, UsbDevice device, byte[] rawFirmware) throws Exception {
        UsbDeviceConnection connection = usbManager.openDevice(device);
        if (connection == null) {
            throw new Exception("Unable to open USB connection");
        }

        UsbInterface intf = device.getInterface(0);
        connection.claimInterface(intf, true);

        UsbEndpoint epOut = null;
        UsbEndpoint epIn = null;

        for (int i = 0; i < intf.getEndpointCount(); i++) {
            UsbEndpoint ep = intf.getEndpoint(i);
            if (ep.getDirection() == UsbConstants.USB_DIR_OUT) {
                epOut = ep;
            } else if (ep.getDirection() == UsbConstants.USB_DIR_IN) {
                epIn = ep;
            }
        }

        if (epOut == null || epIn == null) {
            connection.releaseInterface(intf);
            connection.close();
            throw new Exception("Endpoint USB OUT or IN not found");
        }

        byte[] inBuffer = new byte[64];

        try {

            byte[] identify = new byte[21];
            identify[0] = (byte) 0xA1;
            identify[1] = 0x12;
            identify[2] = 0x00;
            identify[3] = 0x00;
            identify[4] = 0x00;
            byte[] magic = "MCU ISP & WCH.CN".getBytes(java.nio.charset.StandardCharsets.US_ASCII);
            System.arraycopy(magic, 0, identify, 5, magic.length);

            int sent = connection.bulkTransfer(epOut, identify, identify.length, 1000);
            if (sent < 0) throw new Exception("Error sending IDENTIFY");
            int len = connection.bulkTransfer(epIn, inBuffer, inBuffer.length, 1000);
            if (len < 6 || inBuffer[1] != 0x00) throw new Exception("IDENTIFY failed (status: " + inBuffer[1] + ")");

            byte chipId = inBuffer[4];
            Thread.sleep(30);

            byte[] readConfig = new byte[]{(byte) 0xA7, 0x02, 0x00, 0x1F, 0x00};
            sent = connection.bulkTransfer(epOut, readConfig, readConfig.length, 1000);
            if (sent < 0) throw new Exception("Error sending READ_CONFIG");
            len = connection.bulkTransfer(epIn, inBuffer, inBuffer.length, 1000);
            if (len < 26 || inBuffer[1] != 0x00) throw new Exception("READ_CONFIG not valid");

            byte[] chipUid = new byte[8];
            System.arraycopy(inBuffer, 22, chipUid, 0, 8);

            int uidSum = 0;
            for (byte b : chipUid) {
                uidSum = (uidSum + (b & 0xFF)) & 0xFF;
            }

            byte[] xorKey = new byte[8];
            for (int i = 0; i < 7; i++) {
                xorKey[i] = (byte) uidSum;
            }
            xorKey[7] = (byte) ((uidSum + (chipId & 0xFF)) & 0xFF);

            int expectedKeyChecksum = 0;
            for (byte b : xorKey) {
                expectedKeyChecksum = (expectedKeyChecksum + (b & 0xFF)) & 0xFF;
            }
            Thread.sleep(30);

            byte[] firmware;
            if (rawFirmware.length % 1024 != 0) {
                int padding = 1024 - (rawFirmware.length % 1024);
                firmware = new byte[rawFirmware.length + padding];
                System.arraycopy(rawFirmware, 0, firmware, 0, rawFirmware.length);
            } else {
                firmware = rawFirmware;
            }

            int sectors = (firmware.length / 1024) + 1;
            if (sectors < 8) sectors = 8;

            byte[] erase = new byte[]{
                    (byte) 0xA4, 0x04, 0x00,
                    (byte) (sectors & 0xFF),
                    (byte) ((sectors >> 8) & 0xFF),
                    (byte) ((sectors >> 16) & 0xFF),
                    (byte) ((sectors >> 24) & 0xFF)
            };
            sent = connection.bulkTransfer(epOut, erase, erase.length, 1000);
            if (sent < 0) throw new Exception("Error sending ERASE");
            len = connection.bulkTransfer(epIn, inBuffer, inBuffer.length, 6000);
            if (len < 2 || inBuffer[1] != 0x00) throw new Exception("Error clearing Flash");
            Thread.sleep(500);

            byte[] ispKeyCmd = new byte[3 + 0x1E];
            ispKeyCmd[0] = (byte) 0xA3;
            ispKeyCmd[1] = 0x1E;
            ispKeyCmd[2] = 0x00;

            sent = connection.bulkTransfer(epOut, ispKeyCmd, ispKeyCmd.length, 1000);
            if (sent < 0) throw new Exception("Error sending ISP_KEY");
            len = connection.bulkTransfer(epIn, inBuffer, inBuffer.length, 1000);
            if (len < 5 || inBuffer[1] != 0x00) throw new Exception("ISP_KEY command failed");

            int receivedKeyChecksum = inBuffer[4] & 0xFF;
            if (receivedKeyChecksum != expectedKeyChecksum) {
                throw new Exception("Wrong checksum ISP_KEY: waited 0x" +
                        Integer.toHexString(expectedKeyChecksum) + " received 0x" +
                        Integer.toHexString(receivedKeyChecksum));
            }
            Thread.sleep(30);

            final int CHUNK = 56;
            int address = 0;

            while (address < firmware.length) {
                int end = Math.min(address + CHUNK, firmware.length);
                int chunkLen = end - address;
                int payloadSize = 1 + 4 + chunkLen;

                byte[] packet = new byte[3 + payloadSize];
                packet[0] = (byte) 0xA5;
                packet[1] = (byte) (payloadSize & 0xFF);
                packet[2] = (byte) ((payloadSize >> 8) & 0xFF);
                packet[3] = (byte) (address & 0xFF);
                packet[4] = (byte) ((address >> 8) & 0xFF);
                packet[5] = (byte) ((address >> 16) & 0xFF);
                packet[6] = (byte) ((address >> 24) & 0xFF);
                packet[7] = 0x00;

                for (int i = 0; i < chunkLen; i++) {
                    byte rawByte = firmware[address + i];
                    byte k = xorKey[i % 8];
                    packet[8 + i] = (byte) (rawByte ^ k);
                }

                sent = connection.bulkTransfer(epOut, packet, packet.length, 1000);
                if (sent < 0) throw new Exception("Error writing block to address 0x" + Integer.toHexString(address));

                len = connection.bulkTransfer(epIn, inBuffer, inBuffer.length, 1000);
                if (len < 2 || inBuffer[1] != 0x00) {
                    throw new Exception("Failed ACK write to 0x" + Integer.toHexString(address));
                }

                address += chunkLen;
            }

            byte[] emptyPacket = new byte[]{
                    (byte) 0xA5, 0x05, 0x00,
                    (byte) (address & 0xFF),
                    (byte) ((address >> 8) & 0xFF),
                    (byte) ((address >> 16) & 0xFF),
                    (byte) ((address >> 24) & 0xFF),
                    0x00
            };
            connection.bulkTransfer(epOut, emptyPacket, emptyPacket.length, 1000);
            connection.bulkTransfer(epIn, inBuffer, inBuffer.length, 1000);
            Thread.sleep(50);

            byte[] ispEnd = new byte[]{(byte) 0xA2, 0x01, 0x00, 0x01};
            connection.bulkTransfer(epOut, ispEnd, ispEnd.length, 1000);
            try {
                connection.bulkTransfer(epIn, inBuffer, inBuffer.length, 500);
            } catch (Exception ignored) {}

        } finally {
            connection.releaseInterface(intf);
            connection.close();
        }
    }
}
