// MarkdownView.tsx — markdown rendering component.
// The sole dangerouslySetInnerHTML entry point in the app: HTML comes from lib/markdown.ts's
// marked → DOMPurify whitelist pipeline (same constraints as the old version). memo compares by text,
// so unchanged blocks skip re-rendering.

import { memo, useMemo } from 'react'
import {
  decodeCaption,
  renderMarkdown,
  renderMarkdownTokens,
  type AnswerMarkdownPart,
} from '../../lib/markdown'
import { ArtifactImage } from './images'

export const MarkdownView = memo(function MarkdownView({
  text,
  className = 'md',
  answerMarkdown,
}: {
  text: string
  className?: string
  answerMarkdown?: readonly AnswerMarkdownPart[]
}) {
  const content = useMemo(() => {
    if (!answerMarkdown) return renderMarkdown(text)
    return answerMarkdown.map((part) =>
      part.kind === 'markdown'
        ? { kind: 'html' as const, html: renderMarkdownTokens(part.tokens) }
        : { ...part, caption: decodeCaption(part.caption) },
    )
  }, [text, answerMarkdown])
  if (typeof content === 'string')
    return <div className={className} dangerouslySetInnerHTML={{ __html: content }} />
  return (
    <div className={className}>
      {content.map((part, i) =>
        part.kind === 'html' ? (
          <div className="md-answer-text" key={i} dangerouslySetInnerHTML={{ __html: part.html }} />
        ) : (
          <figure className="answer-figure" key={`${i}:${part.artifact.id}:${part.artifact.size}`}>
            <ArtifactImage
              artifact={part.artifact}
              alt={part.caption}
              className="answer-figure-image"
            />
            <figcaption>{part.caption}</figcaption>
          </figure>
        ),
      )}
    </div>
  )
})
