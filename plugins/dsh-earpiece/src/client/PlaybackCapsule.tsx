import { useEffect, useRef, useState } from 'react'
import type { EarpieceTranscriptSegment } from '../types.ts'
import type { EarpieceKey } from './locales.ts'
import css from './EarpieceStudio.module.css'

export interface PlaybackRequest {
  segment: EarpieceTranscriptSegment
  seq: number
  segments?: readonly EarpieceTranscriptSegment[]
}

export interface PlaybackCapsuleProps {
  t: (key: EarpieceKey) => string
  request: PlaybackRequest | null
  onPlayingChange?: (playing: boolean) => void
  onError?: (message: string) => void
  onNext?: (segment: EarpieceTranscriptSegment, segments: readonly EarpieceTranscriptSegment[]) => void
  onClose: () => void
}

function elapsed(seconds: number) {
  return Math.floor(seconds / 60) + ':' + String(Math.floor(seconds % 60)).padStart(2, '0')
}

export function PlaybackCapsule({ request, t, onPlayingChange, onError, onClose, onNext }: PlaybackCapsuleProps): JSX.Element {
  const audio = useRef<HTMLAudioElement>(null)
  const attempt = useRef(0)
  const [playing, setPlaying] = useState(false)
  const [position, setPosition] = useState(0)
  const [duration, setDuration] = useState(0)
  const [speed, setSpeed] = useState(1)
  const chunkId = request?.segment.chunkId
  const offsetMs = request?.segment.offsetMs
  const seq = request?.seq

  function report(active: boolean) {
    setPlaying(active)
    onPlayingChange?.(active)
  }

  function play(player: HTMLAudioElement) {
    const current = ++attempt.current
    void player.play().catch(error => {
      if (current !== attempt.current || error?.name === 'AbortError') return
      report(false)
      onError?.(t('playError'))
    })
  }

  useEffect(() => {
    const player = audio.current!
    if (chunkId === undefined || offsetMs === undefined) {
      if (player.hasAttribute('src')) {
        player.removeAttribute('src')
        report(false)
      }
      return
    }
    const target = Math.max(0, offsetMs / 1000)
    const src = '/earpiece/audio/' + chunkId
    const seek = () => {
      player.currentTime = target
      setPosition(target)
      setDuration(Number.isFinite(player.duration) ? player.duration : 0)
    }
    if (player.getAttribute('src') !== src) player.src = src
    if (player.readyState < 1) player.addEventListener('loadedmetadata', seek, { once: true })
    seek()
    play(player)
    return () => {
      attempt.current++
      player.removeEventListener('loadedmetadata', seek)
      player.pause()
    }
  }, [chunkId, offsetMs, seq])

  function cycleSpeed() {
    const next = speed === 1.5 ? 1 : speed + 0.25
    audio.current!.defaultPlaybackRate = next
    audio.current!.playbackRate = next
    setSpeed(next)
  }

  return <>
    <audio ref={audio} preload="none" aria-label={t('play')} className={css.hiddenAudio}
      onPlay={() => report(true)} onPause={() => report(false)} onEnded={() => {
        report(false)
        if (!request?.segments) return
        const next = request.segments.find(s => s.startMs > request.segment.startMs && s.chunkId !== chunkId)
        if (next) onNext?.(next, request.segments)
      }}
      onTimeUpdate={e => setPosition(e.currentTarget.currentTime)}
      onDurationChange={e => setDuration(Number.isFinite(e.currentTarget.duration) ? e.currentTarget.duration : 0)} />
    {request && <div className={css.playbackDock}>
      <div className={css.playbackCapsule}>
        <button type="button" className={css.playCircle} aria-label={t(playing ? 'pause' : 'resume')}
          onClick={() => playing ? audio.current!.pause() : play(audio.current!)}>
          <svg aria-hidden="true" width="16" height="16" viewBox="0 0 16 16" fill="currentColor">
            <path d={playing ? 'M3 2h4v12H3zM9 2h4v12H9z' : 'M4 2L14 8 4 14Z'} />
          </svg>
        </button>
        <div className={css.playInfo}>
          <div>
            <span>{[request.segment.speakerLabel, request.segment.text].filter(Boolean).join(' · ')}</span>
            <small>{elapsed(position)} / {elapsed(duration)}</small>
          </div>
          <input type="range" className={css.scrubRange} aria-label={t('progress')} aria-valuetext={elapsed(position)}
            min={0} max={duration} step={0.01} value={Math.min(position, duration)} disabled={!duration}
            style={{ backgroundSize: (duration ? 100 * position / duration : 0) + '% 100%' }}
            onChange={e => {
              const value = e.currentTarget.valueAsNumber
              audio.current!.currentTime = value
              setPosition(value)
            }} />
        </div>
        <button type="button" className={css.speedBtn} aria-label={t('speed')} onClick={cycleSpeed}>{speed}x</button>
        <button type="button" className={css.closeBtn} aria-label={t('closePlayer')}
          onClick={onClose}>×</button>
      </div>
    </div>}
  </>
}
