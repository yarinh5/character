import { useEffect, useState } from "react";
import { supabase } from "@/integrations/supabase/client";

type GiftAttachmentPreviewProps = {
  attachmentId: string;
  enabled: boolean;
  accessGeneration?: number;
  className?: string;
};

export function GiftAttachmentPreview({
  attachmentId,
  enabled,
  accessGeneration = 0,
  className,
}: GiftAttachmentPreviewProps) {
  if (!enabled || !attachmentId) return null;
  return (
    <PreviewImage
      key={`${attachmentId}:${accessGeneration}`}
      attachmentId={attachmentId}
      className={className}
    />
  );
}

function PreviewImage({
  attachmentId,
  className = "aspect-[4/3] w-full rounded-md object-cover",
}: Pick<GiftAttachmentPreviewProps, "attachmentId" | "className">) {
  const [preview, setPreview] = useState<string | null>(null);

  useEffect(() => {
    let active = true;
    async function load() {
      const { data, error } = await supabase.rpc("get_gift_attachment_preview", {
        _attachment_id: attachmentId,
      });
      if (
        active &&
        !error &&
        typeof data === "string" &&
        data.length >= 40 &&
        data.length <= 684 &&
        /^UklGR[A-Za-z0-9+/]+={0,2}$/.test(data)
      ) {
        setPreview(data);
      }
    }
    void load().catch(() => undefined);
    return () => {
      active = false;
    };
  }, [attachmentId]);

  if (!preview) return null;
  return (
    <img
      className={className}
      src={`data:image/webp;base64,${preview}`}
      alt="תצוגה מטושטשת של תמונה נעולה"
      onError={() => setPreview(null)}
    />
  );
}
