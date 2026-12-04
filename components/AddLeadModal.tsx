'use client'

import { useMemo, useState } from 'react'
import { X, Loader2, UserPlus, AlertCircle } from 'lucide-react'
import { getNicheFields, NICHES, type FieldDef } from '@/lib/niches'
import { parseBudget } from '@/lib/lead-import'

type Props = { onClose: () => void; onSuccess: () => void }

// Design tokens (kept consistent with this file's existing look)
const BG_OVERLAY = 'rgba(15,23,42,0.4)'
const BG_MODAL   = '#FFFFFF'
const BORDER     = '#E2E8F0'
const ACCENT     = '#1D4ED8'
const TEXT       = '#0F172A'
const MUTED      = '#64748B'
const DANGER     = '#EF4444'

const inputStyle: React.CSSProperties = {
  width: '100%', padding: '9px 12px', background: '#F8FAFC',
  border: `1px solid ${BORDER}`, borderRadius: 9, color: TEXT, fontSize: 13,
  outline: 'none', boxSizing: 'border-box',
}
const selectStyle: React.CSSProperties = { ...inputStyle, cursor: 'pointer' }

// How a niche field maps onto the POST body / custom_fields.
function fieldStateKey(f: FieldDef): string {
  return f.storage === 'core' ? (f.coreColumn as string) : f.key
}

export function AddLeadModal({ onClose, onSuccess }: Props) {
  const [industry, setIndustry] = useState<string>('Real Estate')
  const fields = useMemo(() => getNicheFields(industry), [industry])

  const [values, setValues] = useState<Record<string, string>>({})
  const [errors, setErrors] = useState<{ general?: string; name?: string; contact?: string }>({})
  const [loading, setLoading] = useState(false)
  const [duplicate, setDuplicate] = useState<{ id: string; name: string } | null>(null)

  const set = (key: string) => (e: React.ChangeEvent<HTMLInputElement | HTMLSelectElement | HTMLTextAreaElement>) => {
    setValues(prev => ({ ...prev, [key]: e.target.value }))
    setErrors({}); setDuplicate(null)
  }

  // Split the niche field values into core (POST body) + custom_fields.
  const build = () => {
    const byCore: Record<string, string> = {}
    const customFields: Record<string, string> = {}
    for (const f of fields) {
      const val = (values[fieldStateKey(f)] ?? '').trim()
      if (!val) continue
      if (f.storage === 'custom')          customFields[f.key] = val
      else if (f.coreColumn === 'notes')   customFields['Notes'] = val   // no notes column — mirror import
      else                                 byCore[f.coreColumn as string] = val
    }
    return { byCore, customFields }
  }

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault()
    const { byCore, customFields } = build()

    const errs: typeof errors = {}
    if (!byCore.name) errs.name = 'Name is required'
    if (!byCore.phone && !byCore.email) errs.contact = 'Add a phone or an email'
    setErrors(errs)
    if (Object.keys(errs).length) return

    setLoading(true)
    try {
      const budget = byCore.budget ? parseBudget(byCore.budget) : { min: null, max: null }
      const res = await fetch('/api/crm/leads', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          firstName:    byCore.name,
          phone:        byCore.phone || undefined,
          email:        byCore.email || undefined,
          city:         byCore.city || undefined,
          sourcePortal: byCore.source || undefined,
          propertyType: byCore.propertyType ? [byCore.propertyType] : undefined,
          timeline:     byCore.timeline || undefined,
          budgetMin:    budget.min ?? undefined,
          budgetMax:    budget.max ?? undefined,
          dealValue:    byCore.dealValue ? Number(String(byCore.dealValue).replace(/[^\d.]/g, '')) || undefined : undefined,
          industry,
          customFields,
          status: 'New',
        }),
      })
      const json = await res.json()
      if (res.status === 409 && json.duplicate) {
        setDuplicate({ id: json.existingId, name: json.error.replace('Lead already exists: ', '') })
        return
      }
      if (json.error) throw new Error(json.error)
      onSuccess()
    } catch (err) {
      setErrors({ general: err instanceof Error ? err.message : 'Something went wrong' })
    } finally {
      setLoading(false)
    }
  }

  const renderInput = (f: FieldDef) => {
    const key = fieldStateKey(f)
    const val = values[key] ?? ''
    const invalid = (f.coreColumn === 'name' && errors.name) ? true : false
    const common = { value: val, onChange: set(key), style: { ...inputStyle, borderColor: invalid ? 'rgba(239,68,68,0.5)' : BORDER } }
    if (f.type === 'textarea') return <textarea rows={2} placeholder={f.label} {...common} style={{ ...common.style, resize: 'vertical' as const }} />
    if (f.type === 'select' && f.options) {
      return (
        <select value={val} onChange={set(key)} style={selectStyle}>
          <option value="">Select…</option>
          {f.options.map(o => <option key={o} value={o}>{o}</option>)}
        </select>
      )
    }
    const htmlType = f.type === 'email' ? 'email' : f.type === 'phone' ? 'tel' : f.type === 'url' ? 'url' : 'text'
    return <input type={htmlType} placeholder={f.label} {...common} />
  }

  return (
    <div style={{ position: 'fixed', inset: 0, background: BG_OVERLAY, zIndex: 50, display: 'flex', alignItems: 'center', justifyContent: 'center', padding: 16 }}
      onClick={e => e.target === e.currentTarget && onClose()}
    >
      <div style={{ background: BG_MODAL, border: `1px solid ${BORDER}`, borderRadius: 16, width: 'min(560px, calc(100vw - 24px))', maxHeight: '90vh', overflow: 'hidden', display: 'flex', flexDirection: 'column', boxShadow: '0 20px 60px rgba(0,0,0,0.12)' }}>
        {/* Header */}
        <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', padding: '16px 20px', borderBottom: `1px solid ${BORDER}` }}>
          <div style={{ display: 'flex', alignItems: 'center', gap: 10 }}>
            <div style={{ width: 36, height: 36, borderRadius: 10, background: 'rgba(29,78,216,0.1)', border: '1px solid rgba(29,78,216,0.2)', display: 'flex', alignItems: 'center', justifyContent: 'center' }}>
              <UserPlus style={{ width: 16, height: 16, color: ACCENT }} />
            </div>
            <div>
              <h2 style={{ fontSize: 15, fontWeight: 700, color: TEXT, margin: 0 }}>Add New Lead</h2>
              <p style={{ fontSize: 12, color: MUTED, margin: 0 }}>Fields adapt to the chosen niche · score is automatic</p>
            </div>
          </div>
          <button onClick={onClose} style={{ width: 32, height: 32, borderRadius: 8, border: `1px solid ${BORDER}`, background: 'transparent', color: MUTED, cursor: 'pointer', display: 'flex', alignItems: 'center', justifyContent: 'center' }}>
            <X style={{ width: 15, height: 15 }} />
          </button>
        </div>

        {/* Body */}
        <form onSubmit={handleSubmit} style={{ overflowY: 'auto', flex: 1, display: 'flex', flexDirection: 'column', gap: 14, padding: '18px 20px' }}>
          {duplicate && (
            <div style={{ background: 'rgba(245,158,11,0.08)', border: '1px solid rgba(245,158,11,0.25)', borderRadius: 10, padding: '10px 14px', display: 'flex', gap: 10, alignItems: 'flex-start' }}>
              <AlertCircle style={{ width: 15, height: 15, color: '#B45309', flexShrink: 0, marginTop: 1 }} />
              <p style={{ fontSize: 12, color: MUTED, margin: 0 }}>A lead already exists: <strong style={{ color: TEXT }}>{duplicate.name}</strong></p>
            </div>
          )}
          {errors.general && (
            <div style={{ background: 'rgba(239,68,68,0.08)', border: '1px solid rgba(239,68,68,0.2)', borderRadius: 10, padding: '10px 14px' }}>
              <p style={{ color: DANGER, fontSize: 13, margin: 0 }}>{errors.general}</p>
            </div>
          )}

          {/* Industry / niche */}
          <div>
            <label style={{ display: 'block', fontSize: 11, fontWeight: 600, color: MUTED, textTransform: 'uppercase', letterSpacing: '0.06em', marginBottom: 6 }}>Industry / niche</label>
            <select value={(NICHES as readonly string[]).includes(industry) ? industry : 'Other'}
              onChange={e => { setIndustry(e.target.value); setValues({}); setErrors({}) }} style={selectStyle}>
              {NICHES.map(n => <option key={n} value={n}>{n}</option>)}
            </select>
          </div>

          {/* Niche fields */}
          {fields.map(f => (
            <div key={fieldStateKey(f)}>
              <label style={{ display: 'block', fontSize: 11, fontWeight: 600, color: MUTED, textTransform: 'uppercase', letterSpacing: '0.06em', marginBottom: 6 }}>
                {f.label}{f.required && <span style={{ color: DANGER, marginLeft: 3 }}>*</span>}
              </label>
              {renderInput(f)}
            </div>
          ))}

          {(errors.name || errors.contact) && (
            <p style={{ fontSize: 12, color: DANGER, margin: 0 }}>{errors.name || errors.contact}</p>
          )}
        </form>

        {/* Footer */}
        <div style={{ padding: '14px 20px', borderTop: `1px solid ${BORDER}`, display: 'flex', gap: 10, justifyContent: 'flex-end' }}>
          <button type="button" onClick={onClose}
            style={{ padding: '9px 20px', background: 'transparent', border: `1px solid ${BORDER}`, borderRadius: 10, color: MUTED, fontSize: 13, fontWeight: 500, cursor: 'pointer' }}>
            Cancel
          </button>
          <button onClick={handleSubmit} disabled={loading}
            style={{ display: 'flex', alignItems: 'center', gap: 6, padding: '9px 20px', background: loading ? 'rgba(29,78,216,0.6)' : ACCENT, border: 'none', borderRadius: 10, color: '#fff', fontSize: 13, fontWeight: 600, cursor: loading ? 'not-allowed' : 'pointer' }}>
            {loading ? <><Loader2 style={{ width: 13, height: 13, animation: 'spin 1s linear infinite' }} />Saving…</> : <><UserPlus style={{ width: 13, height: 13 }} />Add Lead</>}
          </button>
        </div>
      </div>
      <style>{`@keyframes spin { to { transform: rotate(360deg) } }`}</style>
    </div>
  )
}
