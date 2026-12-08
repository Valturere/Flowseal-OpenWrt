# The stock nftables backend accepts 0 (off), keepalive, and packet counts.
capture_settings() {
	jq -ce '
		def window: .=="keepalive" or
			(type=="number" and .==floor and .>=0 and .<=65535);
		(.capture_policy // "compatibility") as $mode |
		if $mode=="compatibility" then {mode:$mode}
		elif $mode=="performance" then
			if .ws!="disabled" then error("WS_REQUIRES_COMPATIBILITY")
			else {mode:$mode,tcp_out:20,tcp_in:10,udp_out:5,udp_in:3} end
		elif $mode=="custom" then
			if .ws!="disabled" then error("WS_REQUIRES_COMPATIBILITY")
			elif (.capture_windows | type!="object" or
				keys!=["tcp_in","tcp_out","udp_in","udp_out"] or
				any(.[]; window|not)) then error("INVALID_CAPTURE_WINDOWS")
			else .capture_windows + {mode:$mode} end
		else error("INVALID_CAPTURE_POLICY") end
	' "$1"
}

render_capture() {
	local settings=$1 scope=$2
	jq -er --argjson policy "$settings" '
		def rules($proto; $ports; $out; $in):
			"NFQWS2_PORTS_\($proto)=\((if $out=="keepalive" then "" else $ports end)|@sh)",
			"NFQWS2_PORTS_\($proto)_KEEPALIVE=\((if $out=="keepalive" then $ports else "" end)|@sh)",
			"NFQWS2_\($proto)_PKT_OUT=\($out)",
			"NFQWS2_\($proto)_PKT_IN=\($in)";
		.capture |
		if $policy.mode=="compatibility" then
			"NFQWS2_PORTS_TCP=\(""|@sh)",
			"NFQWS2_PORTS_UDP=\(""|@sh)",
			"NFQWS2_PORTS_TCP_KEEPALIVE=\(.tcp|@sh)",
			"NFQWS2_PORTS_UDP_KEEPALIVE=\(.udp|@sh)",
			"NFQWS2_TCP_PKT_IN=\(.tcp_reply)",
			"NFQWS2_UDP_PKT_IN=\(.udp_reply)"
		else rules("TCP"; .tcp; $policy.tcp_out; $policy.tcp_in),
		     rules("UDP"; .udp; $policy.udp_out; $policy.udp_in)
		end
	' "$scope"
}
