// OBIUS Comms Send Edge Function
// Sends one message into a conversation, creating the one-to-one conversation
// on first contact. This is the only write path into the comms_* tables.
//
// Slice 1: the recipient must already have an Obius account. The email bridge
// will replace the RECIPIENT_NOT_FOUND branch with "create an email-only
// participant and deliver by mail".

import { serve } from 'https://deno.land/std@0.168.0/http/server.ts';
import {
  verifyAuth,
  createServiceClient,
  jsonResponse,
  errorResponse,
  corsResponse,
} from '../_shared/supabase-client.ts';

interface SendRequest {
  /** Client-generated UUID. Re-sending the same id is a no-op. */
  messageId: string;
  /** Existing conversation. Omit to start (or find) a one-to-one by email. */
  conversationId?: string;
  /** Required when conversationId is omitted. */
  recipientEmail?: string;
  kind?: 'message' | 'share';
  body?: string;
  shareSlug?: string;
  shareTitle?: string;
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const MAX_BODY = 20000;
const MAX_PER_MINUTE = 60;

function directKey(a: string, b: string): string {
  return [a, b].sort().join('|');
}

serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return corsResponse();
  }

  try {
    const { userId } = await verifyAuth(req);
    const supabase = createServiceClient();
    const input: SendRequest = await req.json();

    // ---- Validate ---------------------------------------------------------

    if (!input.messageId || !UUID_RE.test(input.messageId)) {
      return errorResponse('INVALID_INPUT', 'messageId must be a UUID');
    }
    if (input.conversationId && !UUID_RE.test(input.conversationId)) {
      return errorResponse('INVALID_INPUT', 'conversationId must be a UUID');
    }

    const kind = input.kind ?? 'message';
    if (kind !== 'message' && kind !== 'share') {
      return errorResponse('INVALID_INPUT', 'kind must be "message" or "share"');
    }

    const text = (input.body ?? '').trim();
    if (text.length > MAX_BODY) {
      return errorResponse('TOO_LONG', `Messages are limited to ${MAX_BODY} characters`);
    }
    if (kind === 'message' && !text) {
      return errorResponse('INVALID_INPUT', 'body is required');
    }

    let shareSlug: string | null = null;
    let shareTitle: string | null = null;
    if (kind === 'share') {
      if (!input.shareSlug) {
        return errorResponse('INVALID_INPUT', 'shareSlug is required for a share');
      }
      const { data: link } = await supabase
        .from('share_links')
        .select('slug, is_active, deleted_at')
        .eq('slug', input.shareSlug)
        .maybeSingle();
      if (!link || !link.is_active || link.deleted_at) {
        return errorResponse('SHARE_NOT_FOUND', 'That share link is not active', 404);
      }
      shareSlug = link.slug;
      shareTitle = (input.shareTitle ?? '').trim().slice(0, 200) || null;
    }

    // ---- Sender -----------------------------------------------------------

    const { data: senderData, error: senderError } = await supabase.auth.admin.getUserById(userId);
    const sender = senderData?.user;
    if (senderError || !sender?.email) {
      return errorResponse('AUTH_ERROR', 'Could not resolve the sending account', 401);
    }
    const senderEmail = sender.email.toLowerCase();
    const senderName: string | null =
      (sender.user_metadata?.display_name as string | undefined)?.trim() || null;

    // ---- Rate limit -------------------------------------------------------

    const windowStart = Date.now() - 60_000;
    const { count: recentCount } = await supabase
      .from('comms_messages')
      .select('id', { count: 'exact', head: true })
      .eq('sender_user_id', userId)
      .gt('created_at_ms', windowStart);
    if ((recentCount ?? 0) >= MAX_PER_MINUTE) {
      return errorResponse('RATE_LIMITED', 'You are sending too quickly. Try again in a minute.', 429);
    }

    // ---- Resolve the conversation -----------------------------------------

    let conversationId: string | null = null;

    if (input.conversationId) {
      const { data: membership } = await supabase
        .from('comms_participants')
        .select('id')
        .eq('conversation_id', input.conversationId)
        .eq('user_id', userId)
        .maybeSingle();
      if (!membership) {
        // Same answer whether the conversation is missing or simply not yours.
        return errorResponse('NOT_A_PARTICIPANT', 'Conversation not found', 404);
      }
      conversationId = input.conversationId;
    } else {
      const recipientEmail = (input.recipientEmail ?? '').trim().toLowerCase();
      if (!EMAIL_RE.test(recipientEmail)) {
        return errorResponse('INVALID_EMAIL', 'Enter a valid email address');
      }
      if (recipientEmail === senderEmail) {
        return errorResponse('INVALID_EMAIL', 'You cannot start a conversation with yourself');
      }

      const { data: found, error: lookupError } = await supabase
        .rpc('comms_user_for_email', { lookup_email: recipientEmail });
      if (lookupError) {
        console.error('Recipient lookup failed:', lookupError);
        return errorResponse('SERVER_ERROR', 'Could not look up the recipient', 500);
      }
      const recipient = Array.isArray(found) ? found[0] : found;
      if (!recipient?.id) {
        return errorResponse(
          'RECIPIENT_NOT_FOUND',
          'That address is not on Obius yet. Email delivery is coming soon.',
          404,
        );
      }

      const key = directKey(senderEmail, recipientEmail);

      // insert-or-find on the unique direct_key, so two people starting a
      // conversation with each other at the same moment share one.
      await supabase
        .from('comms_conversations')
        .upsert({ direct_key: key, created_by: userId }, { onConflict: 'direct_key', ignoreDuplicates: true });

      const { data: conversation, error: convError } = await supabase
        .from('comms_conversations')
        .select('id')
        .eq('direct_key', key)
        .single();
      if (convError || !conversation) {
        console.error('Conversation create/find failed:', convError);
        return errorResponse('SERVER_ERROR', 'Could not open the conversation', 500);
      }
      conversationId = conversation.id;

      const { error: participantError } = await supabase
        .from('comms_participants')
        .upsert(
          [
            { conversation_id: conversationId, user_id: userId, email: senderEmail, display_name: senderName },
            {
              conversation_id: conversationId,
              user_id: recipient.id,
              email: recipientEmail,
              display_name: recipient.display_name ?? null,
            },
          ],
          { onConflict: 'conversation_id,email', ignoreDuplicates: true },
        );
      if (participantError) {
        console.error('Participant insert failed:', participantError);
        return errorResponse('SERVER_ERROR', 'Could not open the conversation', 500);
      }
    }

    // ---- Insert the message (idempotent on id) ------------------------------

    const { error: insertError } = await supabase
      .from('comms_messages')
      .upsert(
        {
          id: input.messageId.toLowerCase(),
          conversation_id: conversationId,
          sender_user_id: userId,
          sender_email: senderEmail,
          sender_name: senderName,
          kind,
          body: text,
          share_slug: shareSlug,
          share_title: shareTitle,
        },
        { onConflict: 'id', ignoreDuplicates: true },
      );
    if (insertError) {
      console.error('Message insert failed:', insertError);
      return errorResponse('SERVER_ERROR', 'Could not send the message', 500);
    }

    const { data: message, error: readError } = await supabase
      .from('comms_messages')
      .select('id, conversation_id, sender_user_id, sender_email, sender_name, kind, body, share_slug, share_title, created_at_ms')
      .eq('id', input.messageId.toLowerCase())
      .single();
    if (readError || !message) {
      console.error('Message read-back failed:', readError);
      return errorResponse('SERVER_ERROR', 'Could not send the message', 500);
    }

    // The id already existed. Fine if it is this sender retrying the same
    // message; anything else is a collision and must not be reported as sent.
    if (message.conversation_id !== conversationId || message.sender_user_id !== userId) {
      return errorResponse('ID_CONFLICT', 'messageId is already in use', 409);
    }

    return jsonResponse({
      success: true,
      conversationId,
      message: {
        id: message.id,
        conversationId: message.conversation_id,
        senderUserId: message.sender_user_id,
        senderEmail: message.sender_email,
        senderName: message.sender_name,
        kind: message.kind,
        body: message.body,
        shareSlug: message.share_slug,
        shareTitle: message.share_title,
        createdAtMs: message.created_at_ms,
      },
    });
  } catch (error) {
    if (error.name === 'AuthError') {
      return errorResponse('AUTH_ERROR', error.message, 401);
    }
    console.error('Unexpected error:', error);
    return errorResponse('SERVER_ERROR', 'Internal server error', 500);
  }
});
