# Dreamcast (GB-419): the picture module (core/fb, dc_gb_fb.sv) crosses between the console clock (150 MHz, the core's
# MMCM) and the display clocks (LCD or HDMI, through the platform's clock mux). Every crossing is a toggle through two
# ASYNC_REG flip-flops, or data that stays still while such a toggle travels (the request's line, bank and direction; the
# published bank). Without these lines the unrelated clocks were timed as one, with a budget of a fraction of a nanosecond.
# The bound keeps each crossing's data skew below one console clock.
set dc_display [get_clocks -of_objects [get_pins -hierarchical *bufgmux_av/I*]]
set dc_console [get_clocks -of_objects [get_pins -hierarchical -filter {NAME =~ handheld_top/core/fb/ack_c1_reg/C}]]
set_max_delay -datapath_only 6.0 -from $dc_display -to $dc_console
set_max_delay -datapath_only 6.0 -from $dc_console -to $dc_display
# The shell's error flags (capture overflow, display underflow) are counted in the system clock through two flip-flops.
set_max_delay -datapath_only 6.0 -from $dc_display -to [get_cells -hierarchical -filter {NAME =~ handheld_top/core/shell/fb_err_q_reg*}]
# The run flag (system clock) reaches the display side through two flip-flops.
set_max_delay -datapath_only 6.0 -from [get_clocks -of_objects [get_pins -hierarchical -filter {NAME =~ handheld_top/core/shell/fb_err_q_reg[0]/C}]] -to [get_cells -hierarchical -filter {NAME =~ handheld_top/core/fb/run_d1_reg}]

# (GB-420) The framebuffer SRAM's pins (dc_gb_fb, 150 MHz, a word in five clocks) had no constraint: their registers sat wherever the
# placer left them, the address reached the pin after 6.5 to 9.9 ns and the read data the line cache after 7.3 to 8.7 ns, different in
# every build. The output registers now sit in the I/O blocks (the same delay in every build, as the SDRAM's); the read data and the
# direction, which have no register of their own at the pin, get a limit.
set_property IOB TRUE [get_cells -hierarchical -filter {NAME =~ handheld_top/core/fb/sram_address_reg[*] || NAME =~ handheld_top/core/fb/sram_dataOut_reg[*] || NAME =~ handheld_top/core/fb/sram_weN_reg || NAME =~ handheld_top/core/fb/sram_oeN_reg}]
set_max_delay -datapath_only 7.0 -from [get_ports {sram_io[*]}] -to [get_cells -hierarchical -filter {NAME =~ handheld_top/core/fb/slot[*].mem_*_reg}]
set_max_delay -datapath_only 9.0 -from [get_cells -hierarchical -filter {NAME =~ handheld_top/core/fb/sram_dataDir_reg}] -to [get_ports {sram_io[*]}]
