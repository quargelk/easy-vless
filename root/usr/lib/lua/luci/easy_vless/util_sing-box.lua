-- Easy VLESS — derived from PassWall2 25.5.15-1 luasrc/passwall2/util_sing-box.lua
-- (reduced to VLESS / sing-box client-only functionality; see project docs)
module("luci.easy_vless.util_sing-box", package.seeall)
local api = require "luci.easy_vless.api"
local sys = api.sys
local jsonc = api.jsonc
local fs = api.fs
local CACHE_PATH = api.CACHE_PATH
local split = api.split
local ech_domain = {}

-- Easy VLESS: this generator emits the sing-box 1.12 configuration format
-- (typed DNS servers, domain_resolver, rule actions), so 1.12.0 is the minimum.
-- Kept in sync with EV_SINGBOX_MIN_VERSION in /usr/share/easy_vless/utils.sh,
-- which app.sh checks before calling gen_config. Any package providing
-- "sing-box" (sing-box, sing-box-tiny) qualifies if its binary is new enough.
local MIN_SINGBOX_VERSION = "1.12.0"
local local_version = (api.get_app_version("sing-box") or ""):match("[^v]+")

local GLOBAL = {
	DNS_SERVER = {}
}

local GEO_VAR = {
	OK = nil,
	DIR = nil,
	SITE_PATH = nil,
	IP_PATH = nil,
	SITE_TAGS = {},
	IP_TAGS = {},
	TO_SRS_PATH = CACHE_PATH .. "/singbox_srss/"
}

-- one argument of a shell command line, whatever it contains
local function shellquote(v)
	return "'" .. tostring(v):gsub("'", "'\\''") .. "'"
end

-- a geodata code: letters, digits and - _ . ! @ (attributes as in "google@cn")
function valid_geo_code(code)
	return type(code) == "string" and code:match("^[%w_%-%.!@]+$") ~= nil and not code:find("..", 1, true)
end

function check_geoview()
	if not GEO_VAR.OK then
		-- Only get once
		GEO_VAR.OK = (api.finded_com("geoview") and api.compare_versions(api.get_app_version("geoview"), ">=", "0.1.10")) and 1 or 0
	end
	if GEO_VAR.OK == 0 then
		api.log(0, "!!! Note: Geo rules cannot be used if the Geoview component is missing or the version is too low.")
	else
		GEO_VAR.DIR = GEO_VAR.DIR or (api.uci_get_c("@global_rules[0]", "v2ray_location_asset") or "/usr/share/v2ray/"):match("^(.*)/")
		GEO_VAR.SITE_PATH = GEO_VAR.SITE_PATH or (GEO_VAR.DIR .. "/geosite.dat")
		GEO_VAR.IP_PATH = GEO_VAR.IP_PATH or (GEO_VAR.DIR .. "/geoip.dat")
		if not fs.access(GEO_VAR.TO_SRS_PATH) then
			fs.mkdir(GEO_VAR.TO_SRS_PATH)
		end
	end
	return GEO_VAR.OK
end

function geo_convert_srs(var)
	if check_geoview() ~= 1 then
		return
	end
	local geo_path = var["geo_path"]
	local prefix = var["prefix"]
	local rule_name = var["rule_name"]
	-- the code of a "geosite:" / "geoip:" entry comes from a rule (which may
	-- come from an imported file): it names an entry of the .dat file and
	-- becomes part of a file name and of a command line
	if not valid_geo_code(rule_name) then
		api.log(0, string.format("  - %s:%s is not a valid geodata code, skipped", tostring(prefix), tostring(rule_name):sub(1, 40)))
		return
	end
	local output_srs_file = GEO_VAR.TO_SRS_PATH .. prefix .. "-" .. rule_name .. ".srs"
	local bin = api.finded_com("geoview")
	if not fs.access(output_srs_file) and bin then
		local cmd = string.format("%s -type %s -action convert -input %s -list %s -output %s -lowmem=true",
			shellquote(bin), shellquote(prefix), shellquote(geo_path), shellquote(rule_name), shellquote(output_srs_file))
		sys.call(cmd)
		local status = fs.access(output_srs_file) and "success." or "failed!"
		if status == "failed!" then
			api.log(0, string.format("  - %s:%s convert to srs %s", prefix, rule_name, status))
		end
	end
end

local function convert_geofile()
	if check_geoview() ~= 1 then
		return
	end
	local function convert(file_path, prefix, tags)
		if next(tags) and fs.access(file_path) then
			for k in pairs(tags) do
				geo_convert_srs({
					["geo_path"] = file_path,
					["prefix"] = prefix,
					["rule_name"] = k
				})
			end
		end
	end
	--api.log(0, "V2ray/Xray Geo convert to Sing-Box rule-set:")
	convert(GEO_VAR.SITE_PATH, "geosite", GEO_VAR.SITE_TAGS)
	convert(GEO_VAR.IP_PATH, "geoip", GEO_VAR.IP_TAGS)
end

local function get_log_level(s)
	if s == "warning" then s = "warn" end
	return s
end

--[[
local cipherSuites = {
	"TLS_AES_128_GCM_SHA256", "TLS_AES_256_GCM_SHA384", "TLS_CHACHA20_POLY1305_SHA256",
	"TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA", "TLS_ECDHE_ECDSA_WITH_AES_256_CBC_SHA",
	"TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA", "TLS_ECDHE_RSA_WITH_AES_256_CBC_SHA",
	"TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256", "TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384",
	"TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256", "TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384",
	"TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256", "TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256"
}
local cipherSuites_lookup = {}
for i, v in ipairs(cipherSuites) do
	cipherSuites_lookup[v] = true
end
]]--

function gen_outbound(flag, node, tag, proxy_table)
	local result = nil
	if node then
		local node_id = node[".name"]
		if tag == nil then
			tag = node_id
		end
		local remarks = node.remarks

		local proxy_tag, fragment, record_fragment
		if proxy_table ~= nil and type(proxy_table) == "table" then
			proxy_tag = proxy_table.tag or nil
			fragment = (proxy_table.fragment and node.protocol ~= "naive" and not node.hysteria2_realms) and true or nil
			record_fragment = (proxy_table.record_fragment and node.protocol ~= "naive" and not node.hysteria2_realms) and true or nil
		end

		if node.type ~= "sing-box" then
			local new_port
			local run_socks_instance = true
			if NO_RUN then
				TMP_PORT = TMP_PORT and TMP_PORT + 1 or 3001
				new_port = TMP_PORT
				run_socks_instance = nil
			else
				local relay_port = (proxy_tag and node.port) and tostring(node.port) or ""
				if relay_port == "" then
					local cache = api.get_socks_port_by_cache(node_id)
					if cache then
						new_port = cache
						run_socks_instance = nil
					end
				end
				if run_socks_instance then
					new_port = api.get_new_port()
					local config_file = string.format("nodesocks_%s_%s.json", node_id, new_port)
					if tag and node_id and not tag:find(node_id) then
						config_file = string.format("nodesocks_%s_%s_%s.json", tag, node_id, new_port)
					end
					sys.call(string.format('/usr/share/easy_vless/app.sh run_socks "%s"> /dev/null',
						string.format("flag=%s node=%s bind=%s socks_port=%s config_file=%s relay_port=%s",
							new_port, --flag
							node_id, --node
							"127.0.0.1", --bind
							new_port, --socks port
							config_file, --config file
							relay_port --relay port
							)
						)
					)
					if relay_port == "" then
						api.set_socks_port_to_cache(node_id, new_port)
					end
				end
			end
			if new_port then
				node = {
					protocol = "socks",
					address = "127.0.0.1",
					port = new_port
				}
				proxy_tag = "socks <- " .. node_id
			end
		else
			if proxy_tag then
				node.detour = proxy_tag
			end
		end

		if remarks then
			tag = tag .. ":" .. remarks
		end

		node.address = (node.address or ""):lower()

		result = {
			_id = node_id,
			_flag = flag,
			_flag_proxy_tag = proxy_tag,
			tag = tag,
			type = node.protocol,
			server = node.address,
			server_port = tonumber(node.port),
			domain_resolver = {
				server = "local",
				strategy = node.domain_strategy
			},
			detour = node.detour,
		}

		if api.datatypes.hostname(node.address) and node.domain_resolver and (node.domain_resolver_dns or node.domain_resolver_dns_https) then
			local dns_tag = node_id .. "_dns"
			local dns_proto = node.domain_resolver
			local server_address
			local server_port
			local server_path
			if dns_proto == "https" then
				local _a = api.parseURL(node.domain_resolver_dns_https)
				if _a then
					server_address = _a.hostname
					if _a.port then
						server_port = _a.port
					else
						server_port = 443
					end
					server_path = _a.pathname
				end
			else
				server_address = node.domain_resolver_dns
				server_port = 53
				local split = api.split(server_address, ":")
				if #split > 1 then
					server_address = split[1]
					server_port = tonumber(split[#split])
				end
			end
			GLOBAL.DNS_SERVER[node_id] = {
				server = {
					tag = dns_tag,
					type = dns_proto,
					server = server_address,
					server_port = server_port,
					path = server_path,
					domain_resolver = "local",
					detour = "direct"
				},
				domain = node.address
			}
			result.domain_resolver.server = dns_tag
		end

		local tls = nil
		if node.tls == "1" then
			local alpn = nil
			if node.alpn and node.alpn ~= "default" then
				alpn = {}
				string.gsub(node.alpn, '[^' .. "," .. ']+', function(w)
					table.insert(alpn, w)
				end)
			end
			tls = {
				enabled = true,
				disable_sni = (node.tls_disable_sni == "1") and true or false, -- Do not send the server name in ClientHello.
				server_name = node.tls_serverName, -- Used to verify the hostname on the returned certificate, unless the settings are insecure. It is also included in ClientHello to support virtual hosts, unless it is an IP address.
				insecure = node.tls_allowInsecure == "1" or (node.tls_pinSHA256 and node.tls_pinSHA256 ~= ""), -- Accepts any server certificate. (Also compatible with xray's pinnedPeerCertSha256)
				alpn = alpn, -- A list of supported application layer protocols, arranged in order of priority. If both peers support ALPN, the protocol selected will be one of these protocols; otherwise, the connection will fail.
				--max_version = "1.3",
				fragment = fragment,
				record_fragment = record_fragment,
				certificate = (node.tls_certificate == "1" and node.tls_certificate_pem ~= "") and api.split(node.tls_certificate_pem:gsub("\\n", "\n"), "\n") or nil,
				cipher_suites = (node.cipherSuites and node.cipherSuites ~= "") and api.split(node.cipherSuites, ":") or nil,
				ech = (node.ech == "1") and (function()
					local function get_ech_domain(s) --兼容xray "域名+DNS" 格式ech
						local domain, dns = s:match("^([^+]+)%+(.+)$")
						if not domain or not dns then return nil end
						if not (dns:match("^https?://") or dns:match("^tcp://") or dns:match("^udp://") or dns:match("^h2c://")) then
							return nil
						end
						if not domain:match("^[%w%-%.]+%.[%a]+$") then return nil end
						return domain
					end
					local ech = { enabled = true }
					local config = node.ech_config
					local qname = node.ech_query_server_name
					if config and not qname then
						qname = get_ech_domain(config)
						if not qname and not (config:match("%-+%s*BEGIN") and config:match("%-+%s*END")) then
							config = "-----BEGIN ECH CONFIGS-----\n" .. config:gsub("%s+", "") .. "\n-----END ECH CONFIGS-----"
						end
					end
					if qname then
						ech.query_server_name = qname
						ech_domain[qname] = true
					elseif config then
						ech.config = api.split(config:gsub("\\n", "\n"), "\n")
					elseif node.tls_serverName and node.tls_serverName ~= "" then
						ech_domain[node.tls_serverName] = true
					end
					return ech
				end)() or nil,
				utls = (node.utls == "1" or node.reality == "1") and {
					enabled = true,
					fingerprint = node.fingerprint or "chrome"
				} or nil,
				reality = (node.reality == "1") and {
					enabled = true,
					public_key = node.reality_publicKey,
					short_id = node.reality_shortId
				} or nil
			}
		end

		local mux = nil
		if node.mux == "1" then
			mux = {
				enabled = true,
				protocol = node.mux_type or "h2mux",
				max_connections = ( (node.tcpbrutal == "1") and 1 ) or tonumber(node.mux_concurrency) or 4,
				padding = (node.mux_padding == "1") and true or false,
				--min_streams = 4,
				--max_streams = 0,
				brutal = {
					enabled = (node.tcpbrutal == "1") and true or false,
					up_mbps = tonumber(node.tcpbrutal_up_mbps) or 10,
					down_mbps = tonumber(node.tcpbrutal_down_mbps) or 50,
				},
			}
		end

		local v2ray_transport = nil

		if node.transport == "tcp" and node.tcp_guise == "http" and (node.tcp_guise_http_host or "") ~= "" then  -- Simulate X-ray Raw (TCP) transmission
			v2ray_transport = {
				type = "http",
				host = node.tcp_guise_http_host,
				path = node.tcp_guise_http_path and (function()
						local first = node.tcp_guise_http_path[1]
						return (first == "" or not first) and "/" or first
					end)() or "/",
				headers = node.user_agent and {
					["User-Agent"] = node.user_agent
				} or nil,
			}
			-- TLS is not enforced. If TLS is not configured, plain HTTP 1.1 will be used.
		end

		if node.transport == "http" then
			v2ray_transport = {
				type = "http",
				host = node.http_host or {},
				path = node.http_path or "/",
				headers = node.user_agent and {
					["User-Agent"] = node.user_agent
				} or nil,
				idle_timeout = (node.http_h2_health_check == "1") and api.format_go_time(node.http_h2_read_idle_timeout, "15s") or nil,
				ping_timeout = (node.http_h2_health_check == "1") and api.format_go_time(node.http_h2_health_check_timeout, "15s") or nil,
			}
			-- TLS is not enforced. If TLS is not configured, plain HTTP 1.1 will be used.
		end

		if node.transport == "ws" then
			v2ray_transport = {
				type = "ws",
				path = node.ws_path or "/",
				headers = (node.ws_host or node.user_agent) and {
					Host = node.ws_host,
					["User-Agent"] = node.user_agent
				} or nil,
				max_early_data = tonumber(node.ws_maxEarlyData) or nil,
				early_data_header_name = (node.ws_earlyDataHeaderName) and node.ws_earlyDataHeaderName or nil -- For compatibility with Xray-core, set it to Sec-WebSocket-Protocol. It needs to be consistent with the server.
			}
		end

		if node.transport == "httpupgrade" then
			v2ray_transport = {
				type = "httpupgrade",
				host = node.httpupgrade_host,
				path = node.httpupgrade_path or "/",
				headers = node.user_agent and {
					["User-Agent"] = node.user_agent
				} or nil
			}
		end

		if node.transport == "quic" then
			v2ray_transport = {
				type = "quic"
			}
			-- There is no additional encryption support: it's essentially re-encryption. And Xray-core is incompatible with v2ray-core here.
		end

		if node.transport == "grpc" then
			v2ray_transport = {
				type = "grpc",
				service_name = node.grpc_serviceName,
				idle_timeout = (node.grpc_health_check == "1") and api.format_go_time(node.grpc_idle_timeout, "15s") or nil,
				ping_timeout = (node.grpc_health_check == "1") and api.format_go_time(node.grpc_health_check_timeout, "15s") or nil,
				permit_without_stream = (node.grpc_permit_without_stream == "1") and true or nil,
			}
		end

		local protocol_table = nil

		if node.protocol == "socks" then
			protocol_table = {
				version = "5",
				username = (node.username and node.password) and node.username or nil,
				password = (node.username and node.password) and node.password or nil,
				udp_over_tcp = node.uot == "1" and {
					enabled = true,
					version = 2
				} or nil,
			}
		end

		if node.protocol == "http" then
			protocol_table = {
				username = (node.username and node.password) and node.username or nil,
				password = (node.username and node.password) and node.password or nil,
				path = nil,
				headers = nil,
				tls = tls
			}
		end

		if node.protocol == "vless" then
			protocol_table = {
				uuid = node.uuid,
				flow = (node.tls == '1' and node.flow) and node.flow or nil,
				tls = tls,
				packet_encoding = "xudp", -- UDP packet encoding. (Empty): Disabled. packetaddr: Supported by v2ray 5+. xudp: Supported by xray.
				multiplex = mux,
				transport = v2ray_transport,
			}
		end

		-- Easy VLESS 1.1: Trojan (sing-box "trojan" outbound: password, tls,
		-- multiplex, V2Ray transport)
		if node.protocol == "trojan" then
			protocol_table = {
				password = node.password,
				tls = tls,
				multiplex = mux,
				transport = v2ray_transport,
			}
		end

		if protocol_table then
			for key, value in pairs(protocol_table) do
				result[key] = value
			end
		end
	end
	return result
end

function gen_config(var)
	local flag = var["flag"]
	local log = var["log"] or "0"
	local loglevel = var["loglevel"] or "warn"
	local logfile = var["logfile"] or "/dev/null"
	local node_id = var["node"]
	local server_host = var["server_host"]
	local server_port = var["server_port"]
	local tcp_proxy_way = var["tcp_proxy_way"]
	local redir_port = var["redir_port"]
	local local_socks_address = var["local_socks_address"] or "0.0.0.0"
	local local_socks_port = var["local_socks_port"]
	local local_socks_username = var["local_socks_username"]
	local local_socks_password = var["local_socks_password"]
	local local_http_address = var["local_http_address"] or "0.0.0.0"
	local local_http_port = var["local_http_port"]
	local local_http_username = var["local_http_username"]
	local local_http_password = var["local_http_password"]
	local dns_listen_port = var["dns_listen_port"]
	local direct_dns_udp_server = var["direct_dns_udp_server"]
	local direct_dns_udp_port = var["direct_dns_udp_port"]
	local direct_dns_tcp_server = var["direct_dns_tcp_server"]
	local direct_dns_tcp_port = var["direct_dns_tcp_port"]
	local direct_dns_query_strategy = var["direct_dns_query_strategy"]
	local direct_ipset = var["direct_ipset"]
	local direct_nftset = var["direct_nftset"]
	local remote_dns_udp_server = var["remote_dns_udp_server"]
	local remote_dns_udp_port = var["remote_dns_udp_port"]
	local remote_dns_quic = var["remote_dns_quic"]
	local remote_dns_tcp_server = var["remote_dns_tcp_server"]
	local remote_dns_tcp_port = var["remote_dns_tcp_port"]
	local remote_dns_tls = var["remote_dns_tls"]
	local remote_dns_doh_url = var["remote_dns_doh_url"]
	local remote_dns_doh_host = var["remote_dns_doh_host"]
	local remote_dns_doh_ip = var["remote_dns_doh_ip"]
	local remote_dns_doh_port = var["remote_dns_doh_port"]
	local remote_dns_http3 = var["remote_dns_http3"]
	local remote_dns_detour = var["remote_dns_detour"]
	local remote_dns_query_strategy = var["remote_dns_query_strategy"]
	local remote_dns_fake = var["remote_dns_fake"]
	local remote_dns_client_ip = var["remote_dns_client_ip"]
	local remote_rewrite_ttl = var["remote_rewrite_ttl"] or "30"
	local dns_cache = var["dns_cache"]
	NO_RUN = var["no_run"]

	local dns_domain_rules = {}
	local dns = {}
	local inbounds = {}
	local outbounds = {}
	local rule_set_table = {}
	local COMMON = {}
	-- Easy VLESS 0.9.0: route rule (table) -> shunt_rules section id, for
	-- the meta file read by Route Explain (see the end of gen_config)
	local rule_meta = {}

	local CACHE_TEXT_FILE = CACHE_PATH .. "/cache_" .. flag .. ".txt"

	local singbox_settings = api.uci_get_c("@global_singbox[0]") or {}

	local route = {
		rules = {}
	}

	local experimental = nil

	function add_rule_set(tab)
		if tab and next(tab) and tab.tag and not rule_set_table[tab.tag]then
			rule_set_table[tab.tag] = tab
		end
	end

	function parse_rule_set(w, rs)
		-- Format: remote:https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-netflix.srs'
		-- Format: local:/usr/share/sing-box/geosite-netflix.srs'
		local result = nil
		if w and #w > 0 then
			if w:find("local:") == 1 or w:find("remote:") == 1 then
				local _type = w:sub(1, w:find(":") - 1) -- "local" or "remote"
				w = w:sub(w:find(":") + 1, #w)
				local format = nil
				local filename = w:sub(-w:reverse():find("/") + 1) -- geosite-netflix.srs
				local suffix = ""
				local find_doc = filename:reverse():find("%.")
				if find_doc then
					suffix = filename:sub(-find_doc + 1) -- "srs" or "json"
				end
				if suffix == "srs" then
					format = "binary"
				elseif suffix == "json" then
					format = "source"
				end
				if format then
					local rule_set_tag = filename:sub(1, filename:find("%.") - 1) --geosite-netflix
					if rule_set_tag and #rule_set_tag > 0 then
						if rs then
							rule_set_tag = "rs_" .. rule_set_tag
						end
						result = {
							type = _type,
							tag = rule_set_tag,
							format = format,
							path = _type == "local" and w or nil,
							url = _type == "remote" and w or nil,
							--download_detour = _type == "remote" and "",
							--update_interval = _type == "remote" and "",
						}
					end
				end
			end
		end
		return result
	end

	function geo_rule_set(prefix, rule_name)
		local output_srs_file = "local:" .. GEO_VAR.TO_SRS_PATH .. prefix .. "-" .. rule_name .. ".srs"
		return parse_rule_set(output_srs_file)
	end

	local node = nil
	if node_id then
		node = api.uci_get_c(node_id)
	end

	if local_socks_port then
		local inbound = {
			type = "socks",
			tag = "socks-in",
			listen = local_socks_address,
			listen_port = tonumber(local_socks_port),
		}
		if local_socks_username and local_socks_password and local_socks_username ~= "" and local_socks_password ~= "" then
			inbound.users = {
				{
					username = local_socks_username,
					password = local_socks_password
				}
			}
		end
		table.insert(inbounds, inbound)
		table.insert(route.rules, {
			action = "sniff",
			inbound = inbound.tag
		})
	end

	if local_http_port then
		local inbound = {
			type = "http",
			tag = "http-in",
			listen = local_http_address,
			listen_port = tonumber(local_http_port)
		}
		if local_http_username and local_http_password and local_http_username ~= "" and local_http_password ~= "" then
			inbound.users = {
				{
					username = local_http_username,
					password = local_http_password
				}
			}
		end
		table.insert(inbounds, inbound)
	end

	if redir_port then
		local inbound_tproxy = {
			type = "tproxy",
			tag = "tproxy",
			listen = "::",
			listen_port = tonumber(redir_port),
		}
		if tcp_proxy_way ~= "tproxy" then
			local inbound = {
				type = "redirect",
				tag = "redirect_tcp",
				listen = "::",
				listen_port = tonumber(redir_port),
			}
			table.insert(inbounds, inbound)
			table.insert(route.rules, {
				action = "sniff",
				inbound = inbound.tag
			})

			inbound_tproxy.tag = "tproxy_udp"
			inbound_tproxy.network = "udp"
		end

		table.insert(inbounds, inbound_tproxy)
		table.insert(route.rules, {
			action = "sniff",
			inbound = inbound_tproxy.tag
		})
	end

	if node then
		if node.protocol ~= "_shunt" then
			-- create shunt logic
			local tmp_node = {
				remarks = node.remarks,
				type = "sing-box",
				protocol = "_shunt",
				default_node = node[".name"],
			}
			tmp_node.fakedns = remote_dns_fake
			tmp_node.default_fakedns = remote_dns_fake
			node = tmp_node
		end

		if server_host and server_port then
			default_node_address = server_host
			default_node_port = server_port
		end

		function get_node_by_id(node_id)
			local section
			if type(node_id) == "table" then
				section = node_id
			elseif type(node_id) == "string" then
				if node_id == "" or node_id == "nil" then return nil end
				section = api.uci_get_c(node_id) or {}
			else
				return nil
			end
			if section[".type"] == "socks" then
				return {
					[".name"] = section[".name"],
					remarks = "socks[%s]" % section.port,
					type = "sing-box",
					protocol = "socks",
					address = "127.0.0.1",
					port = section.port,
					uot = "1"
				}
			end
			if section[".type"] == "nodes" then
				return section
			end
			return nil
		end

		function gen_urltest_outbound(_node)
			local urltest_id = _node[".name"]
			local urltest_tag = "urltest-" .. urltest_id
			-- existing urltest
			for _, v in ipairs(outbounds) do
				if v.tag == urltest_tag then
					return v, true
				end
			end
			-- new urltest
			local ut_nodes
			if _node.node_add_mode and _node.node_add_mode == "batch" then
				ut_nodes = api.get_batch_nodes(_node)
			else
				ut_nodes = _node.urltest_node
			end
			local valid_nodes = {}
			for i = 1, #(ut_nodes or {}) do
				local ut_node_id = ut_nodes[i]
				local ut_node_tag = "ut-" .. ut_node_id
				local is_new_ut_node = true
				for _, outbound in ipairs(outbounds) do
					if string.sub(outbound.tag, 1, #ut_node_tag) == ut_node_tag then
						is_new_ut_node = false
						valid_nodes[#valid_nodes + 1] = outbound.tag
						break
					end
				end
				if is_new_ut_node then
					local outboundTag = gen_outbound_get_tag(flag, ut_node_id, ut_node_tag, { fragment = singbox_settings.fragment == "1" or nil, record_fragment = singbox_settings.record_fragment == "1" or nil })
					if outboundTag then
						valid_nodes[#valid_nodes + 1] = outboundTag
					end
				end
			end
			if #valid_nodes == 0 then return nil end
			local outbound = {
				type = "urltest",
				tag = urltest_tag,
				outbounds = valid_nodes,
				url = _node.urltest_url or "https://x.com", -- Easy VLESS URL Test default
				interval = (api.format_go_time(_node.urltest_interval) ~= "0s") and api.format_go_time(_node.urltest_interval) or "3m",
				tolerance = (_node.urltest_tolerance and tonumber(_node.urltest_tolerance) > 0) and tonumber(_node.urltest_tolerance) or 50,
				idle_timeout = (api.format_go_time(_node.urltest_idle_timeout) ~= "0s") and api.format_go_time(_node.urltest_idle_timeout) or "30m",
				interrupt_exist_connections = (_node.urltest_interrupt_exist_connections == "true" or _node.urltest_interrupt_exist_connections == "1") and true or false
			}
			return outbound
		end

		-- servers in the selector of Automatic; one chosen beyond them is
		-- loaded with a reload of sing-box
		local AUTO_MEMBERS = 320

		function set_outbound_detour(node, outbound, outbounds_table)
			if not node or not outbound or not outbounds_table then return nil end
			local default_outTag = outbound.tag
			local last_insert_outbound

			if node.chain_proxy == "1" and node.preproxy_node then
				if outbound["_flag_proxy_tag"] then
					--Ignore
				else
					local preproxy_node = get_node_by_id(node.preproxy_node)
					if preproxy_node then
						local preproxy_outbound, exist
						if preproxy_node.protocol == "_urltest" then
							preproxy_outbound, exist = gen_urltest_outbound(preproxy_node)
						else
							preproxy_outbound = gen_outbound(node[".name"], preproxy_node)
						end
						if preproxy_outbound then
							outbound.tag = preproxy_outbound.tag .. " -> " .. outbound.tag
							outbound.detour = preproxy_outbound.tag
							if not exist then
								last_insert_outbound = preproxy_outbound
							end
							default_outTag = outbound.tag
						end
					end
				end
			end
			if node.chain_proxy == "2" and node.to_node then
				local to_node = get_node_by_id(node.to_node)
				if to_node then
					-- Landing Node not support use special node.
					if to_node.protocol:find("^_") then
						to_node = nil
					end
				end
				if to_node then
					local to_outbound
					if to_node.type ~= "sing-box" then
						local tag = to_node[".name"]
						local new_port = api.get_new_port()
						table.insert(inbounds, {
							type = "direct",
							tag = tag,
							listen = "127.0.0.1",
							listen_port = new_port,
							override_address = to_node.address,
							override_port = tonumber(to_node.port),
						})
						table.insert(rules, 1, {
							action = "route",
							inbound = {tag},
							outbound = outbound.tag,
						})
						if to_node.tls_serverName == nil then
							to_node.tls_serverName = to_node.address
						end
						to_node.address = "127.0.0.1"
						to_node.port = new_port
						to_outbound = gen_outbound(node[".name"], to_node, tag, {
							tag = tag,
						})
					else
						to_outbound = gen_outbound(node[".name"], to_node)
					end
					if to_outbound then
						to_outbound.tag = outbound.tag .. " -> " .. to_outbound.tag
						if to_node.type == "sing-box" then
							to_outbound.detour = outbound.tag
						end
						table.insert(outbounds_table, to_outbound)
						default_outTag = to_outbound.tag
					end
				end
			end
			if node.chain_proxy == "3" and node.outbound_iface then
				outbound.detour = nil
				outbound.bind_interface = node.outbound_iface
			end
			return default_outTag, last_insert_outbound
		end

		-- Easy VLESS 1.4.0: "Automatic" (auto.lua) is one selector over the
		-- candidate servers, shared by everything that points to it, so a
		-- switch needs no restart (failover.lua, Clash API). The member tags
		-- differ with every generation, so a selection remembered in
		-- sing-box's cache never overrides the configured server. Instances
		-- the service does not switch get the server in use only. Without any
		-- usable server the target is "block", never direct.
		function gen_auto_outbound()
			if COMMON.auto_tag then return COMMON.auto_tag end
			local auto = require "luci.easy_vless.auto"
			local state = auto.state(auto.sections(api.uci))
			local ids, seen = {}, {}
			local function take(id)
				local n = state.servers[id] and api.uci_get_c(id)
				if n and n.type == "sing-box" and not seen[id] and #ids < AUTO_MEMBERS then
					seen[id] = true
					ids[#ids + 1] = id
				end
			end
			take(state.current)
			local switching = flag == "acl_default" or flag == "ev_check"
			for _, id in ipairs(state.candidates) do
				if not switching and #ids > 0 then break end
				take(id)
			end

			local random = io.open("/dev/urandom", "rb")
			local nonce = random and random:read(2) or ""
			if random then random:close() end
			nonce = string.format("%02x%02x", nonce:byte(1) or 0, nonce:byte(2) or 0)

			local tags, members, current = {}, {}, nil
			for _, id in ipairs(ids) do
				local tag = gen_outbound_get_tag(flag, id, "au" .. nonce .. "-" .. id, {
					fragment = singbox_settings.fragment == "1",
					record_fragment = singbox_settings.record_fragment == "1",
				})
				if tag then
					tags[#tags + 1] = tag
					members[id] = tag
					current = current or tag
				end
				if not switching and current then break end
			end
			if not current then
				api.log(1, "!!! Automatic has no usable server: connections that would go to it are blocked.")
				COMMON.auto_tag = "block"
			else
				-- their addresses are already in the direct nftables set and
				-- their sockets carry the bypass mark: no rule per member
				for _, o in ipairs(outbounds) do
					if o["_id"] and members[o["_id"]] == o.tag and members[o["_id"]] ~= current then
						o["_no_bypass_rule"] = true
					end
				end
				table.insert(outbounds, {
					type = "selector",
					tag = "automatic",
					outbounds = tags,
					default = members[state.current] or current,
					-- open connections stay where they are; failover.lua
					-- closes those of a server that failed
					interrupt_exist_connections = false,
				})
				COMMON.failover = { selector = "automatic", members = members }
				COMMON.auto_tag = "automatic"
			end
			return COMMON.auto_tag
		end

		function gen_outbound_get_tag(flag, node_id, tag, proxy_table)
			if not node_id or node_id == "nil" then return nil end
			local node = get_node_by_id(node_id)
			if node and node.protocol == "_auto" then return gen_auto_outbound() end
			if not tag then tag = node[".name"] end
			if node then
				if proxy_table.chain_proxy == "1" or proxy_table.chain_proxy == "2" then
					node.chain_proxy = proxy_table.chain_proxy
					node.preproxy_node = proxy_table.chain_proxy == "1" and proxy_table.preproxy_node
					node.to_node = proxy_table.chain_proxy == "2" and proxy_table.to_node
					proxy_table.chain_proxy = nil
					proxy_table.preproxy_node = nil
					proxy_table.to_node = nil
				end
				local outbound, exist
				if node.protocol == "_urltest" then
					outbound, exist = gen_urltest_outbound(node)
					if exist then
						return outbound.tag
					end
				elseif node.protocol == "_iface" then
					if node.iface then
						outbound = {
							tag = tag,
							type = "direct",
							bind_interface = node.iface,
							routing_mark = 255,
						}
						-- an interface name, not a path and not shell text
						if node.iface:match("^[%w_%.%-]+$") then
							fs.mkdirr(api.TMP_IFACE_PATH)
							local f = io.open(api.TMP_IFACE_PATH .. "/" .. node.iface, "a")
							if f then f:close() end
						end
					end
				else
					if tag == "default" then
						if default_node_address and default_node_port then
							node.address = default_node_address
							node.port = default_node_port
						end
					end
					for _, _outbound in ipairs(outbounds) do
						-- Avoid generating duplicate nested processes
						if _outbound["_flag_proxy_tag"] and _outbound["_flag_proxy_tag"]:find("socks <- " .. node[".name"], 1, true) then
							outbound = api.clone(_outbound)
							outbound.tag = tag
							break
						end
					end
					if not outbound then
						outbound = gen_outbound(flag, node, tag, proxy_table)
					end
				end
				if outbound then
					local default_outbound_tag, last_insert_outbound = set_outbound_detour(node, outbound, outbounds)
					table.insert(outbounds, outbound)
					if last_insert_outbound then
						table.insert(outbounds, last_insert_outbound)
					end
					return default_outbound_tag
				end
			end
		end

		rules = {}

		if node.protocol == "_shunt" then
			inner_fakedns = node.fakedns or "0"

			local function gen_shunt_node(rule_name, _node_id)
				if not rule_name then return nil end
				if not _node_id then _node_id = node[rule_name] end
				if _node_id == "_direct" then
					return "direct"
				elseif _node_id == "_blackhole" then
					return "block"
				elseif _node_id == "_default" and rule_name ~= "default" then
					return "default"
				elseif _node_id then
					local proxy_table = {
						fragment = singbox_settings.fragment == "1",
						record_fragment = singbox_settings.record_fragment == "1",
					}
					local preproxy_node_id = node[rule_name .. "_proxy_tag"]
					if preproxy_node_id == _node_id then preproxy_node_id = nil end
					if preproxy_node_id then
						proxy_table.chain_proxy = "2"
						proxy_table.to_node = _node_id
						return gen_outbound_get_tag(flag, preproxy_node_id, rule_name, proxy_table)
					else
						return gen_outbound_get_tag(flag, _node_id, rule_name, proxy_table)
					end
				end
				return nil
			end

			--default_node
			local default_node_id = node.default_node or "_direct"
			COMMON.default_outbound_tag = gen_shunt_node("default", default_node_id)
			-- a server that no longer exists or cannot be generated: reject,
			-- never silently go direct
			if not COMMON.default_outbound_tag and default_node_id ~= "" then
				api.log(1, "!!! The server of Default is not usable: connections that would go to it are blocked until another one is selected.")
				COMMON.default_outbound_tag = "block"
			end

			if inner_fakedns == "1" and node["default_fakedns"] == "1" then
				remote_dns_fake = true
			end

			--shunt rule
			api.uci_foreach_c("shunt_rules", function(e)
				-- Easy VLESS 0.5.0: merge prepared domain resources
				-- (shunt_rules.domain_resource) into the rule's domain list.
				e.domain_list = api.rule_domain_list(e)
				if node["shunt_group"] ~= e.group then
					return
				end
				local outboundTag = gen_shunt_node(e[".name"])
				if outboundTag and e.remarks then
					if outboundTag == "default" then
						outboundTag = COMMON.default_outbound_tag
					end
					local protocols = nil
					if e["protocol"] and e["protocol"] ~= "" then
						protocols = {}
						string.gsub(e["protocol"], '[^' .. " " .. ']+', function(w)
							table.insert(protocols, w)
						end)
					end

					local inboundTag = nil
					if e["inbound"] and e["inbound"] ~= "" then
						inboundTag = {}
						if e["inbound"]:find("tproxy") then
							if redir_port then
								if tcp_proxy_way == "tproxy" then
									table.insert(inboundTag, "tproxy")
								else
									table.insert(inboundTag, "redirect_tcp")
									table.insert(inboundTag, "tproxy_udp")
								end
							end
						end
						if e["inbound"]:find("socks") then
							if local_socks_port then
								table.insert(inboundTag, "socks-in")
							end
						end
					end
					
					local rule = {
						action = "route",
						inbound = inboundTag,
						outbound = outboundTag,
						protocol = protocols
					}

					if outboundTag == "block" then
						rule.action = "reject"
						rule.outbound = nil
					end

					if e.network then
						local network = {}
						string.gsub(e.network, '[^' .. "," .. ']+', function(w)
							table.insert(network, w)
						end)
						rule.network = network
					end

					if e.source then
						local source_ip_cidr = {}
						local source_is_private = false
						string.gsub(e.source, '[^' .. " " .. ']+', function(w)
							if w:find("geoip:") == 1 then
								local _geoip = w:sub(1 + #"geoip:")
								if _geoip == "private" then
									source_is_private = true
								end
							else
								table.insert(source_ip_cidr, w)
							end
						end)
						rule.source_ip_cidr = #source_ip_cidr > 0 and source_ip_cidr or nil
						rule.source_ip_is_private = source_is_private and true or nil
					end

					-- Easy VLESS: source port condition enabled (PassWall2 25.5.15-1
					-- ships this block commented out as "too low usage rate";
					-- sing-box 1.12 supports source_port/source_port_range and
					-- Rule Manage exposes the field).
					if e.sourcePort then
						local source_port = {}
						local source_port_range = {}
						string.gsub(e.sourcePort, '[^' .. "," .. ']+', function(w)
							if tonumber(w) and tonumber(w) >= 1 and tonumber(w) <= 65535 then
								table.insert(source_port, tonumber(w))
							else
								table.insert(source_port_range, w)
							end
						end)
						rule.source_port = #source_port > 0 and source_port or nil
						rule.source_port_range = #source_port_range > 0 and source_port_range or nil
					end

					if e.port then
						local port = {}
						local port_range = {}
						string.gsub(e.port, '[^' .. "," .. ']+', function(w)
							if tonumber(w) and tonumber(w) >= 1 and tonumber(w) <= 65535 then
								table.insert(port, tonumber(w))
							else
								table.insert(port_range, w)
							end
						end)
						rule.port = #port > 0 and port or nil
						rule.port_range = #port_range > 0 and port_range or nil
					end

					local rule_set = {}

					if e.domain_list then
						local domain_table = {
							shunt_tag = e[".name"],
							outboundTag = outboundTag,
							domain = {},
							domain_suffix = {},
							domain_keyword = {},
							domain_regex = {},
							rule_set = {},
							fakedns = nil,
							invert = e.invert == "1" and true or nil
						}
						string.gsub(e.domain_list, '[^' .. "\r\n" .. ']+', function(w)
							if w:find("#") == 1 then return end
							if w:find("geosite:") == 1 then
								local _geosite = w:sub(1 + #"geosite:")
								local t = geo_rule_set("geosite", _geosite)
								if t then
									GEO_VAR.SITE_TAGS[_geosite] = true
									add_rule_set(t)
									table.insert(rule_set, t.tag)
									table.insert(domain_table.rule_set, t.tag)
								end
							elseif w:find("regexp:") == 1 then
								table.insert(domain_table.domain_regex, w:sub(1 + #"regexp:"))
							elseif w:find("full:") == 1 then
								table.insert(domain_table.domain, w:sub(1 + #"full:"))
							elseif w:find("domain:") == 1 then
								table.insert(domain_table.domain_suffix, w:sub(1 + #"domain:"))
							elseif w:find("rule-set:", 1, true) == 1 or w:find("rs:") == 1 then
								w = w:sub(w:find(":") + 1, #w)
								local t = parse_rule_set(w, true)
								if t then
									add_rule_set(t)
									table.insert(rule_set, t.tag)
									table.insert(domain_table.rule_set, t.tag)
								end
							else
								table.insert(domain_table.domain_keyword, w)
							end
						end)
						rule.domain = #domain_table.domain > 0 and domain_table.domain or nil
						rule.domain_suffix = #domain_table.domain_suffix > 0 and domain_table.domain_suffix or nil
						rule.domain_keyword = #domain_table.domain_keyword > 0 and domain_table.domain_keyword or nil
						rule.domain_regex = #domain_table.domain_regex > 0 and domain_table.domain_regex or nil
						rule.rule_set = #domain_table.rule_set > 0 and domain_table.rule_set or nil
						if inner_fakedns == "1" and node[e[".name"] .. "_fakedns"] == "1" then
							domain_table.fakedns = true
						end

						local b_add = true
						if not rule.domain and not rule.domain_suffix and not rule.domain_keyword and not rule.domain_regex and not rule.rule_set then
							-- No domain
							b_add = nil
						end
						if outboundTag and b_add then
							table.insert(dns_domain_rules, api.clone(domain_table))
						end
					end

					if e.ip_list then
						local ip_cidr = {}
						local is_private = false
						string.gsub(e.ip_list, '[^' .. "\r\n" .. ']+', function(w)
							if w:find("#") == 1 then return end
							if w:find("geoip:") == 1 then
								local _geoip = w:sub(1 + #"geoip:")
								if _geoip == "private" then
									is_private = true
								else
									local t = geo_rule_set("geoip", _geoip)
									if t then
										GEO_VAR.IP_TAGS[_geoip] = true
										add_rule_set(t)
										table.insert(rule_set, t.tag)
									end
								end
							elseif w:find("rule-set:", 1, true) == 1 or w:find("rs:") == 1 then
								w = w:sub(w:find(":") + 1, #w)
								local t = parse_rule_set(w, true)
								if t then
									add_rule_set(t)
									table.insert(rule_set, t.tag)
								end
							else
								table.insert(ip_cidr, w)
							end
						end)

						rule.ip_is_private = is_private and true or nil
						rule.ip_cidr = #ip_cidr > 0 and ip_cidr or nil
					end
					rule.rule_set = #rule_set > 0 and rule_set or nil
					rule.invert = e.invert == "1" and true or nil

					table.insert(rules, rule)
					rule_meta[rule] = e[".name"]
				end
			end)
		end

		for index, value in ipairs(rules) do
			table.insert(route.rules, rules[index])
		end
	end

	if COMMON.default_outbound_tag then
		route.final = COMMON.default_outbound_tag
	end

	dns = {
		servers = {},
		rules = {},
		disable_cache = (dns_cache and dns_cache == "0") and true or false,
		disable_expire = false, -- Disable DNS cache expiration.
		independent_cache = false, -- Make each DNS server's cache independent for specific purposes. If enabled, it will slightly reduce performance.
		reverse_mapping = true, -- After responding to a DNS query, a reverse mapping of the IP address is stored to provide the domain name for routing purposes.
	}

	table.insert(dns.servers, {
		type = "local",
		tag = "local"
	})

	route.default_domain_resolver = {
		server = "local"
	}

	if direct_dns_udp_server then
		table.insert(dns.servers, {
			tag = "direct",
			type = "udp",
			server = direct_dns_udp_server,
			server_port = tonumber(direct_dns_udp_port) or 53,
			detour = "direct",
		})
	elseif direct_dns_tcp_server then
		table.insert(dns.servers, {
			tag = "direct",
			type = "tcp",
			server = direct_dns_tcp_server,
			server_port = tonumber(direct_dns_tcp_port) or 53,
			detour = "direct",
		})
	end

	for i, v in pairs(GLOBAL.DNS_SERVER) do
		if direct_dns_udp_server or direct_dns_tcp_server then
			v.server.domain_resolver = "direct"
		end
		table.insert(dns.servers, v.server)
		table.insert(dns.rules, {
			action = "route",
			server = v.server.tag,
			domain = v.domain,
		})
	end

	local direct_strategy = "prefer_ipv6"
	if direct_dns_query_strategy == "UseIPv4" then
		direct_strategy = "ipv4_only"
	elseif direct_dns_query_strategy == "UseIPv6" then
		direct_strategy = "ipv6_only"
	end

	if dns_listen_port then
		local dns_host = ""
		if flag == "global" then
			dns_host = api.uci_get_c("@global[0]", "dns_hosts") or ""
		else
			flag = flag:gsub("acl_", "")
			local dns_hosts_mode = api.uci_get_c(flag, "dns_hosts_mode") or "default"
			if dns_hosts_mode == "default" then
				dns_host = api.uci_get_c("@global[0]", "dns_hosts") or ""
			elseif dns_hosts_mode == "disable" then
				dns_host = ""
			elseif dns_hosts_mode == "custom" then
				dns_host = api.uci_get_c(flag, "dns_hosts") or ""
			end
		end
		if #dns_host > 0 then
			local domains = {}
			local hosts_server = {
				tag = "hosts",
				type = "hosts",
				predefined = {}
			}
			string.gsub(dns_host, '[^' .. "\r\n" .. ']+', function(w)
				-- "<domain> <address>": the first two words of the line (the
				-- line is a setting, it is never handed to a shell)
				local host, key = w:match("^%s*(%S+)%s+(%S+)")
				if host and key then
					hosts_server.predefined[host] = key
					table.insert(domains, host)
				end
			end)
			if remote_dns_doh_ip and remote_dns_doh_host ~= remote_dns_doh_ip and not api.is_ip(remote_dns_doh_host) then
				hosts_server.predefined[remote_dns_doh_host] = remote_dns_doh_ip
				table.insert(domains, remote_dns_doh_host)
				remote_server_domain_resolver = "hosts"
			end
			if next(hosts_server.predefined) then
				table.insert(dns.servers, hosts_server)
				table.insert(dns.rules, {
					query_type = {
						"A", "AAAA"
					},
					domain = domains,
					server = "hosts"
				})
			end
		end

		if direct_dns_udp_server or direct_dns_tcp_server then
			local nodes_domain = {}
			local nodes_domain_text = sys.exec('uci show easy_vless | grep ".address=" | cut -d "\'" -f 2 | grep "[a-zA-Z]$" | sort -u')
			string.gsub(nodes_domain_text, '[^' .. "\r\n" .. ']+', function(w)
				w = (w or ""):lower()
				table.insert(nodes_domain, w)
			end)
			if #nodes_domain > 0 then
				table.insert(dns_domain_rules, 1, {
					domain = nodes_domain,
					outboundTag = "direct"
				})
			end
		end

		remote_strategy = "prefer_ipv6"
		if remote_dns_query_strategy == "UseIPv4" then
			remote_strategy = "ipv4_only"
		elseif remote_dns_query_strategy == "UseIPv6" then
			remote_strategy = "ipv6_only"
		end

		local remote_server = {
			tag = "remote",
			domain_resolver = "direct",
			detour = COMMON.default_outbound_tag,
		}

		if remote_server_domain_resolver then
			remote_server.domain_resolver = remote_server_domain_resolver
		end

		if remote_dns_detour == "direct" then
			remote_server.detour = "direct"
		end

		if remote_dns_udp_server then
			local server_port = tonumber(remote_dns_udp_port) or 53
			remote_server.type = "udp"
			remote_server.server = remote_dns_udp_server
			remote_server.server_port = server_port
			if remote_dns_quic then
				remote_server.type = "quic"
				remote_server.server_port = 853
			end
		elseif remote_dns_tcp_server then
			local server_port = tonumber(remote_dns_tcp_port) or 53
			remote_server.type = "tcp"
			remote_server.server = remote_dns_tcp_server
			remote_server.server_port = server_port
			if remote_dns_tls then
				remote_server.type = "tls"
				remote_server.server_port = 853
			end
		elseif remote_dns_doh_url then
			local _a = api.parseURL(remote_dns_doh_url)
			if _a then
				remote_server.type = "https"
				if remote_dns_http3 then
					remote_server.type = "h3"
				end
				remote_server.server = _a.hostname
				if _a.port then
					remote_server.server_port = _a.port
				else
					remote_server.server_port = 443
				end
				remote_server.path = _a.pathname
			end
		end

		table.insert(dns.servers, remote_server)

		fakedns_tag = "remote_fakeip"
		if remote_dns_fake or inner_fakedns == "1" then
			table.insert(dns.servers, {
				tag = fakedns_tag,
				type = "fakeip",
				inet4_range = "198.18.0.0/16",
				inet6_range = "fc00::/18",
			})

			if not experimental then
				experimental = {}
			end
			experimental.cache_file = {
				enabled = true,
				store_fakeip = true,
				path = CACHE_PATH .. "/singbox_" .. flag .. ".db"
			}
		end

		local default_dns_flag = "remote"
		if node_id and redir_port then
			local node = get_node_by_id(node_id)
			if node.protocol == "_shunt" then
				if node.default_node == "_direct" then
					default_dns_flag = "direct"
				end
			end
		else default_dns_flag = "direct"
		end
		dns.final = default_dns_flag
		-- Single-stack (ipv4_only / ipv6_only) is enforced per-domain via the
		-- query_type / reject rules generated below. The global dns.strategy applies
		-- to every DNS server that does not set its own query_strategy, so keep it
		-- dual-stack; otherwise a single-stack choice on one path would also force the
		-- other path (e.g. direct / CN domains) into single-stack. See issue #1220.
		dns.strategy = "prefer_ipv6"

		-- DNS in order of shunt
		if dns_domain_rules and #dns_domain_rules > 0 then
			for index, value in ipairs(dns_domain_rules) do
				if value.outboundTag and (value.domain or value.domain_suffix or value.domain_keyword or value.domain_regex or value.rule_set) then
					local dns_rule = {
						action = "route",
						server = value.server or value.outboundTag,
						domain = (value.domain and #value.domain > 0) and value.domain or nil,
						domain_suffix = (value.domain_suffix and #value.domain_suffix > 0) and value.domain_suffix or nil,
						domain_keyword = (value.domain_keyword and #value.domain_keyword > 0) and value.domain_keyword or nil,
						domain_regex = (value.domain_regex and #value.domain_regex > 0) and value.domain_regex or nil,
						rule_set = (value.rule_set and #value.rule_set > 0) and value.rule_set or nil,
						disable_cache = false,
						invert = value.invert,
					}
					if value.outboundTag == "block" then
						dns_rule.action = "predefined"
						dns_rule.rcode = "NOERROR"
						dns_rule.disable_cache = nil
						dns_rule.server = nil
					end
					if value.outboundTag == "direct" then
						local block_rule
						if direct_strategy == "ipv4_only" then
							block_rule = api.clone(dns_rule)
							block_rule.query_type = { "AAAA" }
						elseif direct_strategy == "ipv6_only" then
							block_rule = api.clone(dns_rule)
							block_rule.query_type = { "A" }
						end
						if block_rule then
							block_rule.action = "predefined"
							block_rule.rcode = "NOERROR"
							block_rule.disable_cache = nil
							block_rule.server = nil
							table.insert(dns.rules, block_rule)
						end
					end
					if value.outboundTag ~= "block" and value.outboundTag ~= "direct" then
						dns_rule.server = "remote"
						dns_rule.rewrite_ttl = tonumber(remote_rewrite_ttl)
						if true then
							local block_rule
							if remote_strategy == "ipv4_only" then
								block_rule = api.clone(dns_rule)
								block_rule.query_type = { "AAAA" }
							elseif remote_strategy == "ipv6_only" then
								block_rule = api.clone(dns_rule)
								block_rule.query_type = { "A" }
							end
							if block_rule then
								block_rule.action = "predefined"
								block_rule.rcode = "NOERROR"
								block_rule.disable_cache = nil
								block_rule.server = nil
								block_rule.rewrite_ttl = nil
								table.insert(dns.rules, block_rule)
							end
						end
						dns_rule.client_subnet = remote_dns_client_ip
						if value.outboundTag ~= COMMON.default_outbound_tag and remote_server.server and remote_dns_detour ~= "direct" then
							local remote_dns_server = api.clone(remote_server)
							remote_dns_server.tag = value.shunt_tag
							remote_dns_server.detour = value.outboundTag
							table.insert(dns.servers, remote_dns_server)
							dns_rule.server = remote_dns_server.tag
						end
						if value.fakedns then
							local fakedns_dns_rule = api.clone(dns_rule)
							if remote_strategy == "ipv4_only" then
								fakedns_dns_rule.query_type = { "A" }
							elseif remote_strategy == "ipv6_only" then
								fakedns_dns_rule.query_type = { "AAAA" }
							else
								fakedns_dns_rule.query_type = { "A", "AAAA" }
							end
							fakedns_dns_rule.server = fakedns_tag
							fakedns_dns_rule.rewrite_ttl = 1
							fakedns_dns_rule.disable_cache = true
							fakedns_dns_rule.client_subnet = nil
							table.insert(dns.rules, fakedns_dns_rule)
						end
					end
					table.insert(dns.rules, dns_rule)
				end
			end
		end
		if default_dns_flag == "remote" then
			local block_rule
			local dns_rule_query_type = { "A", "AAAA" }
			if remote_strategy == "ipv4_only" then
				block_rule = {
					query_type = { "AAAA" },
					action = "predefined",
					rcode = "NOERROR"
				}
				dns_rule_query_type = { "A" }
			elseif remote_strategy == "ipv6_only" then
				block_rule = {
					query_type = { "A" },
					action = "predefined",
					rcode = "NOERROR"
				}
				dns_rule_query_type = { "AAAA" }
			end
			if block_rule then
				table.insert(dns.rules, block_rule)
			end
			if remote_dns_fake then
				-- When default is not direct and enable fakedns, default DNS use FakeDNS.
				local fakedns_dns_rule = {
					query_type = dns_rule_query_type,
					server = fakedns_tag,
					disable_cache = true,
					rewrite_ttl = 1
				}
				table.insert(dns.rules, fakedns_dns_rule)
			end
			local remote_dns_rule = {
				server = "remote",
				disable_cache = true,
				rewrite_ttl = tonumber(remote_rewrite_ttl)
			}
			table.insert(dns.rules, remote_dns_rule)
		end
		local dns_in_inbound = {
			type = "direct",
			tag = "dns-in",
			listen = "127.0.0.1",
			listen_port = tonumber(dns_listen_port),
		}
		table.insert(inbounds, dns_in_inbound)
		table.insert(route.rules, 1, {
			action = "sniff",
			inbound = dns_in_inbound.tag
		})
		table.insert(route.rules, 1, {
			action = "hijack-dns",
			inbound = dns_in_inbound.tag
		})

		local content = flag .. node_id .. jsonc.stringify(route.rules)
		if api.cacheFileCompareToLogic(CACHE_TEXT_FILE, content) == false then
			--clear ipset/nftset
			if direct_ipset then
				string.gsub(direct_ipset, '[^' .. "," .. ']+', function(w)
					sys.call("ipset -q -F " .. w)
				end)
				local ipset_prefix_name = "ev_" .. node_id .. "_"
				local ipset_list = sys.exec("ipset list | grep 'Name: ' | grep '" .. ipset_prefix_name .. "' | awk '{print $2}'")
				string.gsub(ipset_list, '[^' .. "\r\n" .. ']+', function(w)
					sys.call("ipset -q -F " .. w)
				end)
			end
			if direct_nftset then
				string.gsub(direct_nftset, '[^' .. "," .. ']+', function(w)
					local split = api.split(w, "#")
					if #split > 3 then
						local ip_type = split[1]
						local family = split[2]
						local table_name = split[3]
						local set_name = split[4]
						sys.call(string.format("nft flush set %s %s %s 2>/dev/null", family, table_name, set_name))
					end
				end)
				local family = "inet"
				local table_name = "easy_vless"
				local nftset_prefix_name = "ev_" .. node_id .. "_"
				local nftset_list = sys.exec("nft -a list sets | grep -E '" .. nftset_prefix_name .. "' | awk -F 'set ' '{print $2}' | awk '{print $1}'")
				string.gsub(nftset_list, '[^' .. "\r\n" .. ']+', function(w)
					sys.call(string.format("nft flush set %s %s %s 2>/dev/null", family, table_name, w))
				end)
			end
		end
	end

	if next(ech_domain) ~= nil then
		table.insert(dns.servers, {
			tag = "ech-dns",
			type = "https",
			server = "223.5.5.5"
		})
		if not dns.rules then dns.rules = {} end
		local domain = {}
		for line, _ in pairs(ech_domain) do domain[#domain+1] = line end
		table.insert(dns.rules, 1, {
			domain = domain,
			server = "ech-dns"
		})
	end

	if COMMON.default_outbound_tag == "block" then
		route.final = nil
		table.insert(route.rules, {
			action = "reject"
		})
	end

	-- a DNS server of a blocked target (the remote DNS follows Default):
	-- sing-box has no "block" outbound and would not start without one. A
	-- proxy that nothing listens on keeps the queries from leaving.
	for _, server in ipairs(dns and dns.servers or {}) do
		if server.detour == "block" then
			table.insert(outbounds, { type = "socks", tag = "block", server = "127.0.0.1", server_port = 1 })
			break
		end
	end

	if next(rule_set_table) then
		route.rule_set = {}
		for k, v in pairs(rule_set_table) do
			table.insert(route.rule_set, v)
		end
	end
	
	-- Easy VLESS: Clash API of the main instance, used by LuCI to read and
	-- trigger URL Test results. Listens on loopback only, secret per start.
	if var["clash_api_port"] then
		experimental = experimental or {}
		experimental.clash_api = {
			external_controller = "127.0.0.1:" .. var["clash_api_port"],
			secret = var["clash_api_secret"]
		}
	end

	if inbounds or outbounds then
		local config = {
			log = {
				disabled = log == "0" and true or false,
				level = get_log_level(loglevel),
				timestamp = true,
				output = logfile,
			},
			dns = dns,
			inbounds = inbounds,
			outbounds = outbounds,
			route = route,
			experimental = experimental,
		}
		table.insert(outbounds, {
			type = "direct",
			tag = "direct",
			routing_mark = 255,
		})
		-- Easy VLESS 0.9.0: what the generated configuration means in terms
		-- of the UCI model, next to the config file (sing-box rejects unknown
		-- fields inside it). Route Explain (explain.lua) evaluates the
		-- generated route / DNS rules and uses this file only to name them:
		--   rules      index of a route rule -> shunt_rules section id
		--   outbounds  outbound tag -> node id (server)
		if var["meta_file"] then
			local meta = { node = node_id, default_outbound = COMMON.default_outbound_tag, rules = {}, outbounds = {},
				failover = COMMON.failover }
			for i, r in ipairs(route.rules) do
				if rule_meta[r] then
					meta.rules[#meta.rules + 1] = { index = i, id = rule_meta[r] }
				end
			end
			for _, o in ipairs(outbounds) do
				if o.tag and o["_id"] then
					meta.outbounds[o.tag] = o["_id"]
				end
			end
			local f = io.open(var["meta_file"], "w")
			if f then
				f:write(jsonc.stringify(meta))
				f:close()
			end
		end
		for index, value in ipairs(config.outbounds) do
			if not value["_flag_proxy_tag"] and not value["_no_bypass_rule"] and not value.detour and value["_id"] and value.server and value.server_port and not NO_RUN then
				sys.call(string.format("echo '%s' >> %s", value["_id"], api.TMP_PATH .. "/direct_node_list"))
			end
			if not value.detour and not value.bind_interface and value.server then
				value.detour = "direct"
			end
			if (value.server and not api.datatypes.hostname(value.server)) and not value.realm then
				value.domain_resolver = nil
			end
			for k, v in pairs(config.outbounds[index]) do
				if k:find("_") == 1 then
					config.outbounds[index][k] = nil
				end
			end
		end
		return jsonc.stringify(config, 1)
	end
end

-- Easy VLESS 1.3.0: configuration of the temporary instance that tests
-- servers (test.sh: Test, Test All and Automatic Failover use this one
-- mechanism). One local SOCKS inbound per server, each routed to exactly that
-- server's outbound; everything else is rejected and there is no direct
-- outbound, so a test can never succeed without the server. route.default_mark
-- keeps the instance's own connections out of the transparent proxy.
--   var.nodes / var.ports   node ids and the SOCKS port of each (same order)
--   var.direct_dns_*        resolver of the server domain names
--   var.meta_file           { ports = { id -> port }, skipped = { id -> why } }
local PROBE_XRAY_TRANSPORT = { tcp = true, raw = true, ws = true, grpc = true, httpupgrade = true, http = true, quic = true }

function gen_probe_config(var)
	local ids, ports = var["nodes"] or {}, var["ports"] or {}
	local inbounds, outbounds, rules = {}, {}, {}
	local meta = { ports = {}, skipped = {} }
	local dns_servers = { { type = "local", tag = "local" } }
	local resolver = "local"
	local proto = var["direct_dns_proto"] == "tcp" and "tcp" or "udp"
	if var["direct_dns_server"] and var["direct_dns_server"] ~= "" then
		table.insert(dns_servers, {
			tag = "direct",
			type = proto,
			server = var["direct_dns_server"],
			server_port = tonumber(var["direct_dns_port"]) or 53,
		})
		resolver = "direct"
	end

	for i, id in ipairs(ids) do
		local node = api.uci_get_c(id)
		local reason
		if type(node) ~= "table" or (node.protocol ~= "vless" and node.protocol ~= "trojan") then
			reason = "unsupported"
		elseif node.type ~= "sing-box" then
			-- an Xray node whose settings sing-box can express is tested as such
			if PROBE_XRAY_TRANSPORT[node.transport or "tcp"] then
				node = api.clone(node)
				node.type = "sing-box"
			else
				reason = "unsupported"
			end
		end
		local outbound
		if not reason then
			local ok, res = pcall(gen_outbound, "probe", node, "probe-" .. i, {})
			if ok and res and res.server and res.server_port then
				outbound = res
			else
				reason = "invalid"
			end
		end
		if outbound then
			local port = tonumber(ports[i])
			for k in pairs(outbound) do
				if k:find("_") == 1 then outbound[k] = nil end
			end
			outbound.detour = nil
			if outbound.domain_resolver then
				if not api.datatypes.hostname(outbound.server) then
					outbound.domain_resolver = nil
				elseif outbound.domain_resolver.server == "local" then
					outbound.domain_resolver.server = resolver
				end
			end
			table.insert(outbounds, outbound)
			table.insert(inbounds, { type = "socks", tag = "in-" .. i, listen = "127.0.0.1", listen_port = port })
			table.insert(rules, { inbound = "in-" .. i, action = "route", outbound = outbound.tag })
			meta.ports[id] = port
		else
			meta.skipped[id] = reason
		end
	end
	table.insert(rules, { action = "reject" })

	for _, v in pairs(GLOBAL.DNS_SERVER) do
		v.server.detour = nil
		v.server.domain_resolver = resolver
		table.insert(dns_servers, v.server)
	end

	if var["meta_file"] then
		local f = io.open(var["meta_file"], "w")
		if f then
			f:write(jsonc.stringify(meta))
			f:close()
		end
	end

	-- without an outbound sing-box would add a direct one: no configuration
	if #outbounds == 0 then return "" end

	return jsonc.stringify({
		log = { level = "warn", timestamp = true },
		dns = { servers = dns_servers, final = resolver },
		inbounds = inbounds,
		outbounds = outbounds,
		route = { rules = rules, default_domain_resolver = { server = resolver }, default_mark = 255 },
	}, 1)
end

function gen_proto_config(var)
	local local_socks_address = var["local_socks_address"] or "0.0.0.0"
	local local_socks_port = var["local_socks_port"]
	local local_socks_username = var["local_socks_username"]
	local local_socks_password = var["local_socks_password"]
	local local_http_address = var["local_http_address"] or "0.0.0.0"
	local local_http_port = var["local_http_port"]
	local local_http_username = var["local_http_username"]
	local local_http_password = var["local_http_password"]
	local server_proto = var["server_proto"]
	local server_address = var["server_address"]
	local server_port = var["server_port"]
	local server_username = var["server_username"]
	local server_password = var["server_password"]

	local inbounds = {}
	local outbounds = {}

	if local_socks_address and local_socks_port then
		local inbound = {
			type = "socks",
			tag = "socks-in",
			listen = local_socks_address,
			listen_port = tonumber(local_socks_port),
		}
		if local_socks_username and local_socks_password and local_socks_username ~= "" and local_socks_password ~= "" then
			inbound.users = {
				username = local_socks_username,
				password = local_socks_password
			}
		end
		table.insert(inbounds, inbound)
	end

	if local_http_address and local_http_port then
		local inbound = {
			type = "http",
			tag = "http-in",
			tls = nil,
			listen = local_http_address,
			listen_port = tonumber(local_http_port),
		}
		if local_http_username and local_http_password and local_http_username ~= "" and local_http_password ~= "" then
			inbound.users = {
				{
					username = local_http_username,
					password = local_http_password
				}
			}
		end
		table.insert(inbounds, inbound)
	end

	if server_proto ~= "nil" and server_address ~= "nil" and server_port ~= "nil" then
		local outbound = {
			type = server_proto,
			tag = "out",
			server = server_address,
			server_port = tonumber(server_port),
			username = (server_username and server_password) and server_username or nil,
			password = (server_username and server_password) and server_password or nil,
		}
		if outbound then table.insert(outbounds, outbound) end
	end
	
	local config = {
		log = {
			disabled = true,
			level = "warn",
			timestamp = true,
		},
		inbounds = inbounds,
		outbounds = outbounds,
	}
	return jsonc.stringify(config, 1)
end

_G.gen_config = gen_config
_G.gen_probe_config = gen_probe_config
_G.gen_proto_config = gen_proto_config
_G.geo_convert_srs = geo_convert_srs

if arg[1] then
	local func =_G[arg[1]]
	if func and not (local_version and api.compare_versions(local_version, ">=", MIN_SINGBOX_VERSION)) then
		io.stderr:write(string.format("sing-box %s is not supported: Easy VLESS requires sing-box >= %s\n", local_version or "(not found)", MIN_SINGBOX_VERSION))
		os.exit(1)
	end
	if func then
		local var = nil
		if arg[2] then
			var = jsonc.parse(arg[2])
		end
		print(func(var))
		if (next(GEO_VAR.SITE_TAGS) or next(GEO_VAR.IP_TAGS)) and not NO_RUN then
			convert_geofile()
		end
	end
end
