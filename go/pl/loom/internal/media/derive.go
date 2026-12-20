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
// Created: 2026/08/12

package media

import (
	"bytes"
	"encoding/base64"
	"image"
	"image/jpeg"
	"image/png"

	xdraw "golang.org/x/image/draw"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
)

// smallerImage makes one lower-resolution variant of an already materialized
// image. It never replaces the image with a larger payload or a text gap.
func smallerImage(src domain.ImageContent) (domain.ImageContent, bool) {
	if base64.StdEncoding.DecodedLen(len(src.Data)) > MaxImageBytes {
		return domain.ImageContent{}, false
	}
	raw, err := base64.StdEncoding.DecodeString(src.Data)
	if err != nil {
		return domain.ImageContent{}, false
	}
	img, err := decodeImage(raw)
	if err != nil {
		return domain.ImageContent{}, false
	}
	longest := max(img.Bounds().Dx(), img.Bounds().Dy())
	if longest <= retryMaxDimension {
		return domain.ImageContent{}, false
	}
	smaller, err := encode(downscale(img, retryMaxDimension))
	return smaller, err == nil && len(smaller.Data) < len(src.Data)
}

// downscale proportionally shrinks img so both dimensions fit maxDim,
// returning img unchanged when it already fits. CatmullRom is a good
// quality/speed trade-off for photographic content (codex uses the
// equivalent Triangle filter; the difference is invisible at this scale).
func downscale(img image.Image, maxDim int) image.Image {
	bounds := img.Bounds()
	w, h := bounds.Dx(), bounds.Dy()
	nw, nh := fitDimensions(w, h, maxDim)
	if nw == w && nh == h {
		return img
	}
	dst := image.NewNRGBA(image.Rect(0, 0, nw, nh))
	xdraw.CatmullRom.Scale(dst, dst.Bounds(), img, bounds, xdraw.Over, nil)
	return dst
}

func fitDimensions(w, h, maxDim int) (int, int) {
	if w <= maxDim && h <= maxDim {
		return w, h
	}
	if w >= h {
		return maxDim, max(1, h*maxDim/w)
	}
	return max(1, w*maxDim/h), maxDim
}

// isOpaque reports whether img has no transparent pixels. Opaque is not on
// the image.Image interface but is implemented by every concrete type the
// supported decoders (and downscale) produce; unknown types conservatively
// report non-opaque so alpha is never silently flattened to jpeg.
func isOpaque(img image.Image) bool {
	if o, ok := img.(interface{ Opaque() bool }); ok {
		return o.Opaque()
	}
	return false
}

// encode re-encodes img for the wire: jpeg for opaque images (smaller,
// matches the photographic majority), png when an alpha channel is present
// (jpeg cannot represent transparency).
func encode(img image.Image) (domain.ImageContent, error) {
	var buf bytes.Buffer
	if isOpaque(img) {
		if err := jpeg.Encode(&buf, img, &jpeg.Options{Quality: jpegQuality}); err != nil {
			return domain.ImageContent{}, domain.NewError(domain.ErrInternal, "media: encode jpeg", domain.WithCause(err))
		}
		return domain.ImageContent{MediaType: "image/jpeg", Data: base64.StdEncoding.EncodeToString(buf.Bytes())}, nil
	}
	if err := png.Encode(&buf, img); err != nil {
		return domain.ImageContent{}, domain.NewError(domain.ErrInternal, "media: encode png", domain.WithCause(err))
	}
	return domain.ImageContent{MediaType: "image/png", Data: base64.StdEncoding.EncodeToString(buf.Bytes())}, nil
}
