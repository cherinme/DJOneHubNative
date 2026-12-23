package main

import "testing"

func TestParseDJIUSBDeviceFromIORegRecognizesQuectelBaiwang(t *testing.T) {
	const output = `+-o IOUSBHostInterface@2  <class IOUSBHostInterface>
      "USB Vendor Name" = "BAIWANG"
      "USBSpeed" = 3
      "idProduct" = 293
      "bInterfaceSubClass" = 0
      "locationID" = 1048576
      "USB Product Name" = "Baiwang"
      "bInterfaceProtocol" = 0
      "idVendor" = 11388
      "bInterfaceNumber" = 2
      "bInterfaceClass" = 255
      "bNumEndpoints" = 3

+-o CDC Ethernet Control Model (ECM)@4  <class IOUSBHostInterface>
      "USB Vendor Name" = "BAIWANG"
      "USBSpeed" = 3
      "idProduct" = 293
      "bInterfaceSubClass" = 6
      "locationID" = 1048576
      "USB Product Name" = "Baiwang"
      "bInterfaceProtocol" = 0
      "idVendor" = 11388
      "bInterfaceNumber" = 4
      "bInterfaceClass" = 2
      "bNumEndpoints" = 1
`
	device := parseDJIUSBDeviceFromIOReg(output)
	if device == nil {
		t.Fatal("expected 2c7c:0125 Baiwang device to be discovered")
	}
	if device.VendorID != "2c7c" || device.ProductID != "0125" {
		t.Fatalf("vid:pid = %s:%s, want 2c7c:0125", device.VendorID, device.ProductID)
	}
	if device.Vendor != "BAIWANG" || device.Product != "Baiwang" {
		t.Fatalf("vendor/product = %q/%q, want BAIWANG/Baiwang", device.Vendor, device.Product)
	}
	if device.LocationID != "0x100000" {
		t.Fatalf("location_id = %q, want 0x100000", device.LocationID)
	}
	if device.Mode != "vendor-specific USB mode" {
		t.Fatalf("mode = %q, want vendor-specific USB mode", device.Mode)
	}
	if len(device.Interfaces) != 2 || device.Interfaces[0].Number != 2 || device.Interfaces[1].Number != 4 {
		t.Fatalf("interfaces = %+v, want [2, 4]", device.Interfaces)
	}
}

func TestParseDJIUSBDeviceFromIORegPrefersDJIOverQuectelAndIsolatesInterfaces(t *testing.T) {
	const output = `+-o IOUSBHostInterface@2  <class IOUSBHostInterface>
      "USB Vendor Name" = "BAIWANG"
      "USB Product Name" = "Baiwang"
      "idVendor" = 11388
      "idProduct" = 293
      "locationID" = 1048576
      "bInterfaceNumber" = 2
      "bInterfaceClass" = 255
      "bNumEndpoints" = 3

+-o IOUSBHostInterface@3  <class IOUSBHostInterface>
      "USB Vendor Name" = "DJI"
      "USB Product Name" = "DJI 4G"
      "idVendor" = 11427
      "idProduct" = 16390
      "locationID" = 2097152
      "bInterfaceNumber" = 3
      "bInterfaceClass" = 255
      "bNumEndpoints" = 3
`
	device := parseDJIUSBDeviceFromIOReg(output)
	if device == nil {
		t.Fatal("expected DJI device to be discovered")
	}
	if device.VendorID != "2ca3" || device.ProductID != "4006" {
		t.Fatalf("vid:pid = %s:%s, want 2ca3:4006", device.VendorID, device.ProductID)
	}
	if len(device.Interfaces) != 1 || device.Interfaces[0].Number != 3 {
		t.Fatalf("interfaces = %+v, want only DJI interface 3", device.Interfaces)
	}
	if device.Mode != "vendor-specific QMI/diagnostic mode" {
		t.Fatalf("mode = %q, want vendor-specific QMI/diagnostic mode", device.Mode)
	}
}

func TestParseDJIUSBDeviceFromIORegIgnoresUnsupportedDevices(t *testing.T) {
	const output = `+-o IOUSBHostInterface@0  <class IOUSBHostInterface>
      "idVendor" = 11388
      "idProduct" = 9999
      "bInterfaceNumber" = 0
      "bInterfaceClass" = 255
`
	if device := parseDJIUSBDeviceFromIOReg(output); device != nil {
		t.Fatalf("unexpected device discovered: %+v", device)
	}
}
