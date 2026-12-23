
# Run by run.py: quartus_stp -t server.tcl
# Each command is a whole memory transaction, so it can be retried safely
# (retrying a single shift would repeat words or skip addresses).
proc open_link {} {
    set hw [lindex [get_hardware_names] 0]
    set dev [lindex [get_device_names -hardware_name $hw] 0]
    open_device -hardware_name $hw -device_name $dev
}
proc reopen_link {} {
    catch {device_unlock}
    catch {close_device}
    after 500
    open_link
}
proc vshift {ir bits val} {
    device_virtual_ir_shift -instance_index 0 -ir_value $ir -no_captured_ir_value
    return [device_virtual_dr_shift -instance_index 0 -length $bits -dr_value $val -value_in_hex]
}
# c RUN | w ADDRHEX CHUNKHEX... | r ADDRHEX COUNT
proc transact {line} {
    set args [lassign $line op a]
    set out {}
    device_lock -timeout 10000
    if {$op eq "c"} {
        vshift 0 32 [format %08X $a]
    } elseif {$op eq "w"} {
        vshift 1 32 $a
        foreach c $args { vshift 2 [expr {[string length $c] * 4}] $c }
    } else {
        vshift 1 32 $a
        for {set i 0} {$i < [lindex $args 0]} {incr i} { lappend out [vshift 3 32 00000000] }
    }
    device_unlock
    return $out
}
proc handle_client {sock addr port} {
    fconfigure $sock -buffering line -translation auto
    puts $sock "@OK ready"
    while {[gets $sock line] >= 0} {
        if {$line eq "quit"} break
        for {set n 1} {$n <= 5} {incr n} {
            if {![catch {transact $line} res]} { puts $sock "@OK $res"; break }
            puts "JTAG error on attempt $n, reopening: [string trim $res]"
            flush stdout
            if {[catch {reopen_link} e]} { puts "reopen failed: [string trim $e]" }
            if {$n == 5} { puts $sock "@ERR [string map {\n { } \r { }} $res]" }
        }
    }
    catch {close_device}
    exit 0
}
open_link
socket -server handle_client -myaddr 127.0.0.1 25400
puts "JTAG TCP server listening on 127.0.0.1:25400"
flush stdout
vwait forever


