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
// Created: 2026/07/26

package agent

import (
	"errors"
	"slices"
	"strings"
	"sync"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
)

// SteerCellCapacity bounds the pending queues (both kinds share it). It is
// a soft cap against runaway scripts; a human cannot out-type it.
const SteerCellCapacity = 8

// ErrSteerCellFull lets the UI restore the draft when the queue is at capacity.
var ErrSteerCellFull = errors.New("prompt queue is full (8 pending)")

// SteerCell is the mailbox between the controller (receiving user input
// while a turn is busy) and the loop (which owns the Run). Messages carry a
// delivery target (deepseek-harness inbox style):
//
//   - steer (next-step): the loop drains this queue in prepare, before
//     every model call, injecting the messages into the RUNNING turn as
//     regular user messages.
//   - followup (next-turn): held back while the turn runs; the controller
//     relays exactly one per turn boundary as the next turn's prompt.
//
// It is session-scoped and volatile: a prompt becomes durable only after
// it is recorded in the transcript. Removing by ID rather than text keeps
// identical submissions independent.
type SteerCell struct {
	mu        sync.Mutex
	steer     []domain.QueuedPrompt
	followups []domain.QueuedPrompt
}

// NewSteerCell creates an empty cell.
func NewSteerCell() *SteerCell { return &SteerCell{} }

// Enqueue returns the accepted prompt and the resulting count for its queue.
func (c *SteerCell) Enqueue(text string, followup bool) (domain.QueuedPrompt, int, error) {
	text = strings.TrimSpace(text)
	if text == "" {
		return domain.QueuedPrompt{}, 0, domain.NewError(domain.ErrInvalidInput, "queued prompt must not be empty")
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if len(c.steer)+len(c.followups) >= SteerCellCapacity {
		return domain.QueuedPrompt{}, 0, ErrSteerCellFull
	}
	out := domain.QueuedPrompt{ID: domain.NewMessageID(), Text: text, Followup: followup}
	if followup {
		c.followups = append(c.followups, out)
		return out, len(c.followups), nil
	}
	c.steer = append(c.steer, out)
	return out, len(c.steer), nil
}

// TakeSteers claims all steers in submission order. Followups wait for the
// next turn and are not eligible for injection.
func (c *SteerCell) TakeSteers() []domain.QueuedPrompt {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.takeSteersLocked()
}

func (c *SteerCell) takeSteersLocked() []domain.QueuedPrompt {
	out := c.steer
	c.steer = nil
	return out
}

// TakeForNextTurn claims steer leftovers first, otherwise one followup.
// Selecting and removing the prompts is a single operation.
func (c *SteerCell) TakeForNextTurn() []domain.QueuedPrompt {
	c.mu.Lock()
	defer c.mu.Unlock()
	if len(c.steer) != 0 {
		return c.takeSteersLocked()
	}
	if len(c.followups) == 0 {
		return nil
	}
	out := c.followups[0]
	c.followups = slices.Delete(c.followups, 0, 1)
	return []domain.QueuedPrompt{out}
}

// Pending returns an independent snapshot in delivery order.
func (c *SteerCell) Pending() []domain.QueuedPrompt {
	c.mu.Lock()
	defer c.mu.Unlock()
	return slices.Concat(c.steer, c.followups)
}

// Withdraw succeeds only while a prompt is still pending, not after a claim.
func (c *SteerCell) Withdraw(id domain.MessageID) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	match := func(p domain.QueuedPrompt) bool { return p.ID == id }
	if i := slices.IndexFunc(c.steer, match); i >= 0 {
		c.steer = slices.Delete(c.steer, i, i+1)
		return true
	}
	if i := slices.IndexFunc(c.followups, match); i >= 0 {
		c.followups = slices.Delete(c.followups, i, i+1)
		return true
	}
	return false
}

// Clear withdraws both queues together and returns what was removed.
func (c *SteerCell) Clear() []domain.QueuedPrompt {
	c.mu.Lock()
	defer c.mu.Unlock()
	out := slices.Concat(c.steer, c.followups)
	c.steer, c.followups = nil, nil
	return out
}
