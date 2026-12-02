import { createHandler } from './app.ts';

Deno.serve(createHandler({
  url: Deno.env.get('SUPABASE_URL') || '',
  publicKey: Deno.env.get('SUPABASE_ANON_KEY') || '',
  origins: ['http://localhost:5173', 'http://127.0.0.1:5173', 'https://teamflow.abhishekjoon.com'],
  mail: {
    apiKey: Deno.env.get('RESEND_API_KEY') || '',
    from: Deno.env.get('TEAMFLOW_EMAIL_FROM') || '',
  },
}));
