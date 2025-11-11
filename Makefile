# ==============================================================================
# VPC Project Automation Makefile
# Automates the setup, testing, and cleanup of the simulated VPC environment.
# ==============================================================================

.PHONY: all setup peer cleanup test validate app-setup
.ONESHELL:
SHELL := /bin/bash

# Configuration Variables
VPC1 := devvpc
VPC2 := testvpc
VPC1_CIDR := 10.0.0.0/16
VPC2_CIDR := 10.1.0.0/16
VPC1_PUB_SUBNET := 10.0.1.0/24
VPC1_PRI_SUBNET := 10.0.2.0/24
VPC2_SUBNET := 10.1.1.0/24
PEER_VETH1 := vp-dev-tes
PEER_VETH2 := vp-tes-dev

# --- Default Target ---
all: setup test cleanup

# ==============================================================================
# SETUP TARGETS (Phase 1: Creation and Peering)
# ==============================================================================

setup: cleanup create-vpcs create-subnets peer app-setup

create-vpcs:
	@echo "--- 1. Creating VPCs: $(VPC1) and $(VPC2) ---"
	./vpcctl create-vpc $(VPC1) $(VPC1_CIDR)
	./vpcctl create-vpc $(VPC2) $(VPC2_CIDR)

create-subnets:
	@echo "--- 2. Adding Subnets and NAT Configuration ---"
	# VPC1 Subnets
	./vpcctl add-subnet $(VPC1) public $(VPC1_PUB_SUBNET) public
	./vpcctl add-subnet $(VPC1) private $(VPC1_PRI_SUBNET) private
	# VPC2 Subnet
	./vpcctl add-subnet $(VPC2) sales $(VPC2_SUBNET) public
	
	@echo "--- 3. Enforcing VPC Isolation by Deleting Default Host Routes ---"
	# Prevents unintended direct communication on the host machine
	ip route del $(VPC1_CIDR) dev vpc-$(VPC1)-br || true
	ip route del $(VPC2_CIDR) dev vpc-$(VPC2)-br || true
	
peer:
	@echo "--- 4. Establishing VPC Peering ---"
	# Cleanup failed Veth links if they exist, ensuring a clean start
	ip link del $(PEER_VETH1) 2>/dev/null || true
	ip link del $(PEER_VETH2) 2>/dev/null || true
	./vpcctl peer-vpcs $(VPC1) $(VPC2)

	@echo "--- 5. Finalizing Peering: Allowing Host FORWARD & ICMP Rules ---"
	# Necessary Host Firewall Rules for Peering
	iptables -A FORWARD -i vpc-$(VPC1)-br -o vpc-$(VPC2)-br -j ACCEPT
	iptables -A FORWARD -i vpc-$(VPC2)-br -o vpc-$(VPC1)-br -j ACCEPT
	# Disable STP on bridges (Fixes ICMP drops)
	ip link set dev vpc-$(VPC1)-br type bridge stp_state 0
	ip link set dev vpc-$(VPC2)-br type bridge stp_state 0
	
	# Allow ICMP traffic from VPC1 into the VPC2 sales subnet (Destination Firewall Fix)
	ip netns exec subnet-$(VPC2)-sales-ns iptables -A INPUT -p icmp -s $(VPC1_CIDR) -j ACCEPT

# ==============================================================================
# APPLICATION & FIREWALL SETUP (Part 4)
# ==============================================================================

app-setup:
	@echo "--- 6. Deploying Test Application (Netcat Listener) ---"
	PRIVATE_NS="subnet-$(VPC1)-private-ns"
	# Ensure the required ALLOW rule is present for port 8000
	ip netns exec $$PRIVATE_NS iptables -A INPUT -p tcp --dport 8000 -j ACCEPT
	# Start persistent netcat listener
	sudo ip netns exec $$PRIVATE_NS bash -c 'while true; do echo -e "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\nFinal Security Group Test SUCCESSFUL\r\n" | nc -l -p 8000; done &'
	sleep 1

# ==============================================================================
# TEST TARGETS (Phase 2: Validation)
# ==============================================================================

test:
	@echo "\n========================================================"
	@echo "         VPC PROJECT VALIDATION TESTS"
	@echo "========================================================\n"
	
	@echo "--- TEST 1: Inter-Subnet Routing (VPC1 Public -> Private) (SUCCESS) ---"
	ip netns exec subnet-$(VPC1)-public-ns ping -c 3 10.0.2.10
	
	@echo "--- TEST 2: Public Outbound NAT (SUCCESS) ---"
	ip netns exec subnet-$(VPC1)-public-ns ping -c 3 8.8.8.8
	
	@echo "--- TEST 3: Private Isolation (FAILURE) ---"
	ip netns exec subnet-$(VPC1)-private-ns ping -c 3 8.8.8.8
	
	@echo "--- TEST 4: VPC Peering (SUCCESS) ---"
	ip netns exec subnet-$(VPC1)-public-ns ping -c 3 10.1.1.10
	
	@echo "--- TEST 5: Security Group Explicit ALLOW (SUCCESS) ---"
	ip netns exec subnet-$(VPC1)-public-ns curl 10.0.2.10:8000

validate: test

# ==============================================================================
# CLEANUP TARGET (Phase 3: Teardown)
# ==============================================================================

cleanup:
	@echo "\n--- Cleaning up all VPC resources ---"
	# Delete the VPCs using the vpcctl script
	./vpcctl delete-vpc $(VPC1) || true
	./vpcctl delete-vpc $(VPC2) || true
	
	# Delete Veth links and host FORWARD rules that might persist
	ip link del $(PEER_VETH1) 2>/dev/null || true
	ip link del $(PEER_VETH2) 2>/dev/null || true
	
	# Cleanup remaining host iptables FORWARD rules
	# (Note: delete-vpc should handle NAT/Masquerade rules)
	iptables -D FORWARD -i vpc-$(VPC1)-br -o vpc-$(VPC2)-br -j ACCEPT 2>/dev/null || true
	iptables -D FORWARD -i vpc-$(VPC2)-br -o vpc-$(VPC1)-br -j ACCEPT 2>/dev/null || true

	@echo "Cleanup complete. Host is back to original state."