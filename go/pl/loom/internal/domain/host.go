// Copyright (c) 2026 The Authors. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// Authors: liubang (it.liubang@gmail.com)
// Created: 2026/08/17

package domain

import (
	"fmt"
	"net/netip"
	"net/url"
	"strings"
)

// CanonicalHost validates and canonicalizes a bare hostname or IP literal:
// no scheme/userinfo/path/port, zone, brackets, or leading/trailing dot. It is the single
// host-normalization implementation shared by the tool side (building the
// typed URLRequest during Prepare) and the policy side (domain rules,
// session domain memory), so the two can never drift apart.
func CanonicalHost(host string) (string, error) {
	h := strings.ToLower(strings.TrimSpace(host))
	h = strings.TrimSuffix(h, ".")
	if h == "" {
		return "", fmt.Errorf("host is empty")
	}
	if ip, err := netip.ParseAddr(h); err == nil && ip.Zone() == "" {
		return ip.Unmap().String(), nil
	}
	if strings.ContainsAny(h, "/:@*[]%") {
		return "", fmt.Errorf("host %q must be a bare hostname or IP (no scheme, path, port, zone, userinfo, or wildcards)", host)
	}
	if strings.HasPrefix(h, ".") || strings.HasSuffix(h, ".") || strings.Contains(h, "..") {
		return "", fmt.Errorf("host %q is not a valid hostname", host)
	}
	return h, nil
}

// IsLoopbackHost reports whether a canonical host is localhost or a loopback
// IP literal. A caller must still check IP addresses resolved at dial time.
func IsLoopbackHost(host string) bool {
	if host == "localhost" {
		return true
	}
	ip, err := netip.ParseAddr(host)
	return err == nil && ip.Zone() == "" && ip.Unmap().IsLoopback()
}

// HostFromURL extracts the canonical host from a URL string. Only http and
// https URLs with a valid host are eligible; anything else reports ok=false.
func HostFromURL(rawURL string) (string, bool) {
	u, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") {
		return "", false
	}
	host, err := CanonicalHost(u.Hostname())
	if err != nil {
		return "", false
	}
	return host, true
}
