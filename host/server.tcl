# Run by run.py: quartus_stp -t server.tcl
set hw [lindex [get_hardware_names] 0]
set dev [lindex [get_device_names -hardware_name $hw] 0]
open_device -hardware_name $hw -device_name $dev
device_lock -timeout 10000

proc handle_client {sock addr port} {
    fconfigure $sock -buffering line -translation auto
    puts $sock "@OK ready"
    while {[gets $sock line] >= 0} {
        if {$line eq "quit"} {
            catch {device_unlock}
            close $sock
            catch {close_device}
            exit 0
        }
        lassign $line ir len val
        set ok 0
        # a burst write (IR 2) is not retried here: run.py re-sends the address first
        set tries [expr {$ir == 2 ? 1 : 5}]
        for {set attempt 0} {$attempt < $tries} {incr attempt} {
            if {![catch {
                device_virtual_ir_shift -instance_index 0 -ir_value $ir -no_captured_ir_value
                set r [device_virtual_dr_shift -instance_index 0 -length $len -dr_value $val -value_in_hex]
            } err]} {
                set ok 1
                break
            }
            after 30
        }
        if {$ok} {
            puts $sock "@OK $r"
        } else {
            puts $sock "@ERR $err"
        }
    }
    close $sock
}

socket -server handle_client -myaddr 127.0.0.1 25400
puts "JTAG TCP server listening on 127.0.0.1:25400"
flush stdout
vwait forever
