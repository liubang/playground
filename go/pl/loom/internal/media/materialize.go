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
	"context"
	"fmt"
	"slices"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
)

// Materialize returns a wire-ready copy of messages with every image
// artifact reference resolved into a derived inline image part (see the
// package doc). The input is never mutated; messages without image
// references are returned as-is (zero-copy fast path).
//
// A reference that cannot be resolved (store read failure, undecodable
// bytes) degrades to a text placeholder instead of failing the whole model
// call — one bad image must not take down the turn (codex's error
// placeholder pattern).
//
// A nil store passes messages through unchanged: sessions without an
// artifact store (tests, hand-assembled runtimes) keep legacy behavior.
func Materialize(ctx context.Context, store domain.ArtifactStore, messages []domain.Message) []domain.Message {
	if store == nil {
		return messages
	}
	return rewriteImages(messages, isModelImageRef, func(part domain.ContentPart) domain.ContentPart {
		return resolve(ctx, store, *part.Artifact)
	}, true)
}

// StripImages is the non-vision counterpart of Materialize: replace every
// model-bound image with an explicit gap rather than send unsupported parts.
func StripImages(messages []domain.Message) []domain.Message {
	return OmitImages(messages, "the active model does not support image input")
}

// ShrinkImages returns a smaller copy of a materialized request when at
// least one image can be reduced. Every image remains present; only the
// wire copy changes, never the canonical transcript or the originals.
func ShrinkImages(messages []domain.Message) ([]domain.Message, bool) {
	changed := false
	out := rewriteImages(messages, isInlineImage, func(part domain.ContentPart) domain.ContentPart {
		if smaller, ok := smallerImage(*part.Image); ok {
			part.Image = new(smaller)
			changed = true
		}
		return part
	}, false)
	if !changed {
		return messages, false
	}
	return out, true
}

// OmitImages replaces model-bound images with text notes in a request-only
// copy. The canonical transcript and any display-only artifacts are untouched.
func OmitImages(messages []domain.Message, reason string) []domain.Message {
	return rewriteImages(messages, IsModelImage, func(part domain.ContentPart) domain.ContentPart {
		label := "image"
		if part.Artifact != nil {
			label += " " + part.Artifact.ID.String()
		}
		return domain.ContentPart{Kind: domain.PartText, Text: fmt.Sprintf("[%s omitted: %s]", label, reason)}
	}, false)
}

// rewriteImages applies rewrite to matching top-level and tool-result
// image parts, returning the input untouched when nothing matches.
// noteAttachments prefixes each TOP-LEVEL image with a text marker anchoring
// it as already-visible (see attachmentNote); tool-result images already
// carry an explanatory header, so they stay a plain 1:1 replacement.
func rewriteImages(messages []domain.Message, matches func(domain.ContentPart) bool, rewrite func(domain.ContentPart) domain.ContentPart, noteAttachments bool) []domain.Message {
	// out stays nil until the first change so the no-image fast path
	// returns the input untouched; once allocated it shadows the canonical
	// history, which is never mutated.
	var out []domain.Message
	for i, msg := range messages {
		derived, changed := rewriteMessageImages(msg, matches, rewrite, noteAttachments)
		if !changed {
			if out != nil {
				out[i] = msg
			}
			continue
		}
		if out == nil {
			out = make([]domain.Message, len(messages))
			copy(out, messages[:i])
		}
		out[i] = derived
	}
	if out == nil {
		return messages
	}
	return out
}

// rewriteMessageImages rewrites the model-bound image parts of one message,
// returning the original message unchanged when nothing matches.
func rewriteMessageImages(msg domain.Message, matches func(domain.ContentPart) bool, rewrite func(domain.ContentPart) domain.ContentPart, noteAttachments bool) (domain.Message, bool) {
	changed := false
	// out stays nil until the first change; the note insertion means the
	// result can be longer than the input, so parts are appended lazily.
	var out []domain.ContentPart
	for i, part := range msg.Parts {
		switch {
		case matches(part):
			if out == nil {
				out = make([]domain.ContentPart, 0, len(msg.Parts)+1)
				out = append(out, msg.Parts[:i]...)
			}
			if noteAttachments {
				out = append(out, attachmentNote())
			}
			out = append(out, rewrite(part))
			changed = true
		case part.ToolResult != nil && slices.ContainsFunc(part.ToolResult.Content, matches):
			if out == nil {
				out = make([]domain.ContentPart, 0, len(msg.Parts))
				out = append(out, msg.Parts[:i]...)
			}
			content := make([]domain.ContentPart, len(part.ToolResult.Content))
			copy(content, part.ToolResult.Content)
			for j, c := range content {
				if matches(c) {
					content[j] = rewrite(c)
				}
			}
			result := *part.ToolResult
			result.Content = content
			p := part
			p.ToolResult = &result
			out = append(out, p)
			changed = true
		default:
			if out != nil {
				out = append(out, part)
			}
		}
	}
	if !changed {
		return msg, false
	}
	msg.Parts = out
	return msg, true
}

// attachmentNote is the wire-side text marker placed immediately before each
// user-attached image. The canonical artifact reference carries no path, yet
// models with a strong tool-call prior otherwise try to "load" the
// already-visible image with view_image — guessing a path from memory or
// context, which can pull an unrelated file into the turn. The adjacent note
// anchors the image as already seen. Only the wire copy carries it; the
// canonical transcript is never touched.
func attachmentNote() domain.ContentPart {
	return domain.ContentPart{
		Kind: domain.PartText,
		Text: "[the image attached to this message follows inline — you can already see it directly; do NOT call view_image for it]",
	}
}

// IsModelImage reports whether a part is an inline image or an artifact
// bound for the model. Display-only artifacts are never model input.
func IsModelImage(part domain.ContentPart) bool {
	return isInlineImage(part) || isModelImageRef(part)
}

func isInlineImage(part domain.ContentPart) bool {
	return part.Kind == domain.PartImage && part.Image != nil
}

func isModelImageRef(part domain.ContentPart) bool {
	return part.Kind == domain.PartArtifact && !part.PresentOnly &&
		part.Artifact != nil && IsImageMediaType(part.Artifact.MediaType)
}

// resolve turns one image artifact reference into a derived inline image
// part, consulting the content-hash cache before touching the store.
func resolve(ctx context.Context, store domain.ArtifactStore, ref domain.ArtifactRef) domain.ContentPart {
	key := ref.ID.String()
	img, ok := deriveCache.get(key)
	if !ok {
		raw, err := store.Read(ctx, ref)
		if err != nil {
			return imagePlaceholder(ref, fmt.Sprintf("read failed: %v", err))
		}
		img, err = Derive(raw)
		if err != nil {
			return imagePlaceholder(ref, err.Error())
		}
		deriveCache.put(key, img)
	}
	image := img // copy; the cache entry is shared
	return domain.ContentPart{Kind: domain.PartImage, Image: &image}
}

// imagePlaceholder degrades an unresolvable image reference to text so the
// model sees a gap it can reason about instead of a failed request.
func imagePlaceholder(ref domain.ArtifactRef, why string) domain.ContentPart {
	return domain.ContentPart{
		Kind: domain.PartText,
		Text: fmt.Sprintf("[image %s unavailable: %s]", ref.ID.String(), why),
	}
}
