import CampaignDetailsClient from "./CampaignDetailsClient";

export function generateStaticParams() {
  return [{ id: "camp-01" }, { id: "camp-02" }];
}

export default function CampaignDetailsPage() {
  return <CampaignDetailsClient />;
}
