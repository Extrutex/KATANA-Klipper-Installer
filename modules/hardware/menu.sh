#!/bin/bash
# ==============================================================================
# KATANA MODULE: Hardware Extensions Menu
# Routes to actual implementations in extras/ modules (the Bed Distance Sensor
# lives in extras/smart_probes.sh with the other probes).
# ==============================================================================

function run_hardware_menu() {
    while true; do
        draw_header "HARDWARE EXTENSIONS"
        echo ""
        echo "  --- Toolchangers & Multi-Material ---"
        echo "  ${C_NEON}[1]${NC}  Multi-Material Menu  (Happy Hare, StealthChanger, MADMAX)"
        echo ""
        echo "  --- Probes / Z-Sensors ---"
        echo "  ${C_NEON}[2]${NC}  Smart Probe Menu     (Beacon, Cartographer, BTT Eddy)"
        echo "  ${C_NEON}[3]${NC}  Bed Distance Sensor  (install)"
        echo "  ${C_RED}[4]${NC}  Bed Distance Sensor  (remove)"
        echo ""
        echo "  [B] Back"
        echo ""
        katana_read_menu ch "  >> SELECT: " "HARDWARE" || return
        
        case $ch in
            1) run_multimaterial_menu ;;
            2) run_smartprobe_menu ;;
            3) install_bed_distance_sensor ;;
            4) remove_bed_distance_sensor ;;
            [bB]) return ;;
            *) log_error "Invalid Selection." ;;
        esac
    done
}
