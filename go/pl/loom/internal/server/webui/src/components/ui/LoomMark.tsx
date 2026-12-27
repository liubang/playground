// LoomMark.tsx — Everforest Woven Diamond brand emblem matching the macOS AppIcon
// and SwiftUI LoomMark (two interlocking sage-green and aqua ribbons rotated ±45°
// with alternating over-under crossings on a dark pine-slate squircle).

import { useId } from 'react'

export function LoomMark({ size = 24, className }: { size?: number; className?: string }) {
  const uid = useId().replace(/:/g, '')
  const bgId = `${uid}-bg`
  const rimId = `${uid}-rim`
  const greenId = `${uid}-grn`
  const aquaId = `${uid}-aqu`
  const ribbonId = `${uid}-rib`
  const nsId = `${uid}-ns`
  const ewId = `${uid}-ew`

  return (
    <svg
      className={className ? `loom-mark ${className}` : 'loom-mark'}
      width={size}
      height={size}
      viewBox="0 0 64 64"
      aria-hidden="true"
    >
      <defs>
        <linearGradient id={bgId} x1="0" y1="0" x2="0" y2="1">
          <stop offset="0%" stopColor="#2E383E" />
          <stop offset="100%" stopColor="#1A2023" />
        </linearGradient>
        <linearGradient id={rimId} x1="0" y1="0" x2="0" y2="1">
          <stop offset="0%" stopColor="#FFFFFF" stopOpacity="0.18" />
          <stop offset="100%" stopColor="#FFFFFF" stopOpacity="0.04" />
        </linearGradient>
        <linearGradient
          id={greenId}
          x1="12.8"
          y1="10.24"
          x2="51.2"
          y2="53.76"
          gradientUnits="userSpaceOnUse"
        >
          <stop offset="0%" stopColor="#C2D99A" />
          <stop offset="50%" stopColor="#A7C080" />
          <stop offset="100%" stopColor="#769454" />
        </linearGradient>
        <linearGradient
          id={aquaId}
          x1="12.8"
          y1="10.24"
          x2="51.2"
          y2="53.76"
          gradientUnits="userSpaceOnUse"
        >
          <stop offset="0%" stopColor="#A6DFD5" />
          <stop offset="50%" stopColor="#7FBBB3" />
          <stop offset="100%" stopColor="#528983" />
        </linearGradient>
        <rect
          id={ribbonId}
          x="-19.84"
          y="-12.16"
          width="39.68"
          height="24.32"
          rx="3.97"
          ry="3.97"
        />
        <clipPath id={nsId}>
          <circle cx="32" cy="14.8" r="5.91" />
          <circle cx="32" cy="49.2" r="5.91" />
        </clipPath>
        <clipPath id={ewId}>
          <circle cx="49.2" cy="32" r="5.91" />
          <circle cx="14.8" cy="32" r="5.91" />
        </clipPath>
      </defs>
      <rect
        x="0.75"
        y="0.75"
        width="62.5"
        height="62.5"
        rx="14.3"
        ry="14.3"
        fill={`url(#${bgId})`}
        stroke={`url(#${rimId})`}
        strokeWidth="1.5"
      />
      <g fill="none" strokeLinecap="round" strokeLinejoin="round">
        <use
          href={`#${ribbonId}`}
          transform="translate(32 32) rotate(-45)"
          stroke={`url(#${greenId})`}
          strokeWidth="5.63"
        />
        <g clipPath={`url(#${nsId})`}>
          <use
            href={`#${ribbonId}`}
            transform="translate(32 32) rotate(45)"
            stroke="#000000"
            strokeOpacity="0.34"
            strokeWidth="7"
          />
        </g>
        <use
          href={`#${ribbonId}`}
          transform="translate(32 32) rotate(45)"
          stroke={`url(#${aquaId})`}
          strokeWidth="5.63"
        />
        <g clipPath={`url(#${ewId})`}>
          <use
            href={`#${ribbonId}`}
            transform="translate(32 32) rotate(-45)"
            stroke="#000000"
            strokeOpacity="0.34"
            strokeWidth="7"
          />
          <use
            href={`#${ribbonId}`}
            transform="translate(32 32) rotate(-45)"
            stroke={`url(#${greenId})`}
            strokeWidth="5.63"
          />
        </g>
      </g>
    </svg>
  )
}

export function LoomBrand({ size = 24, className }: { size?: number; className?: string }) {
  return (
    <span className={className ? `loom-brand ${className}` : 'loom-brand'}>
      <LoomMark size={size} />
      <span className="loom-brand-name">Loom</span>
    </span>
  )
}
