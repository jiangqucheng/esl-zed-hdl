# ip
set ip_name lcd_spi_tx

create_project $ip_name . -force
set proj_fileset [get_filesets sources_1]
add_files -norecurse -scan_for_includes -fileset $proj_fileset [list "lcd_spi_tx.v"]
set_property "top" "$ip_name" $proj_fileset

# s_axi, s_axis, aclk, aresetn and irq are recognised by name
ipx::package_project -root_dir .

set core [ipx::current_core]
set_property vendor {esl} $core
set_property library {user} $core
set_property taxonomy {{/AXI_Infrastructure}} $core
set_property vendor_display_name {ESL} $core
set_property display_name {LCD SPI transmitter} $core
set_property description {Write-only SPI for ST7789 panels: commands over AXI4-Lite, pixels over AXI4-Stream} $core
set_property supported_families {{zynq} {Production} {qzynq} {Production} {azynq} {Production}} $core

ipx::save_core $core
