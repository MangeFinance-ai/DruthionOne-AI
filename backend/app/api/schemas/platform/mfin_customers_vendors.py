"""
MFIN customers and vendors: request and response models for app/api/routes/platform/mfin_customers_vendors.py.

Request models carry the parameter names, types and required flags the API reference
documents; a request is validated against them before anything is called. Response models
are the top level of the reference's sample response, with every field optional. They are
what /docs shows; the answer itself is passed back as the database or function returned it.
"""

from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field


class ListCustomersRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    id: str | None = None
    organization_id: int | None = None
    customer_code: str | None = None
    customer_name: str | None = None
    legal_name: str | None = None
    default_currency_code: str | None = None
    billing_email: str | None = None
    status: str | None = None


class CreateCustomerRequest(BaseModel):
    """Body of POST /rest/v1/customer. The reference lists these fields; other columns of the record are accepted too."""

    model_config = ConfigDict(extra="allow")

    customer_code: str = Field(..., description="A short unique code.", examples=["CUST-001"])
    customer_name: str = Field(..., description="The customer's name.", examples=["Contoso Traders"])
    legal_name: str | None = Field(default=None, description="The registered legal name.", examples=["Contoso Traders Pvt Ltd"])
    billing_email: str | None = Field(default=None, description="Where invoices are sent.", examples=["billing@example.com"])
    organization_id: int = Field(..., description="The organization this record belongs to.", examples=[1042])
    legal_entity_id: UUID | None = Field(default=None, description="Legal entity, if you use more than one.", examples=["16fd2706-8baf-433b-82eb-8c7fada847da"])
    payment_term_id: UUID | None = Field(default=None, description="Default payment term.", examples=["9b2d3f1a-6a44-4c5e-8f0d-2f1f3b7c5a10"])
    default_currency_code: str | None = Field(default=None, description="Default currency.", examples=["INR"])
    tax_identifier: str | None = Field(default=None, description="Tax registration number.", examples=["29ABCDE1234F1Z5"])
    status: str = Field(..., description="ACTIVE or INACTIVE.", examples=["ACTIVE"])


class CreateCustomerRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    id: str | None = None
    organization_id: int | None = None
    customer_code: str | None = None
    customer_name: str | None = None
    status: str | None = None


class UpdateCustomerRequest(BaseModel):
    """Body of PATCH /rest/v1/customer. The reference lists these fields; other columns of the record are accepted too."""

    model_config = ConfigDict(extra="allow")

    billing_email: str | None = Field(default=None, description="Where invoices are sent.", examples=["accounts@example.com"])
    status: str | None = Field(default=None, description="ACTIVE or INACTIVE.", examples=["ACTIVE"])


class UpdateCustomerRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    id: str | None = None
    billing_email: str | None = None
    status: str | None = None


class ListVendorsRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    id: str | None = None
    organization_id: int | None = None
    vendor_code: str | None = None
    vendor_name: str | None = None
    legal_name: str | None = None
    default_currency_code: str | None = None
    vendor_email: str | None = None
    status: str | None = None


class CreateVendorRequest(BaseModel):
    """Body of POST /rest/v1/vendor. The reference lists these fields; other columns of the record are accepted too."""

    model_config = ConfigDict(extra="allow")

    vendor_code: str = Field(..., description="A short unique code.", examples=["VEND-001"])
    vendor_name: str = Field(..., description="The vendor's name.", examples=["Fabrikam Supplies"])
    legal_name: str | None = Field(default=None, description="The registered legal name.", examples=["Fabrikam Supplies LLP"])
    vendor_email: str | None = Field(default=None, description="The vendor's email.", examples=["accounts@example.com"])
    is_1099: bool = Field(..., description="Whether the vendor is 1099 reportable.", examples=[False])
    w9_status: str = Field(..., description="Use NOT_REQUIRED if it does not apply.", examples=["NOT_REQUIRED"])
    organization_id: int = Field(..., description="The organization this record belongs to.", examples=[1042])
    legal_entity_id: UUID | None = Field(default=None, description="Legal entity, if you use more than one.", examples=["16fd2706-8baf-433b-82eb-8c7fada847da"])
    payment_term_id: UUID | None = Field(default=None, description="Default payment term.", examples=["9b2d3f1a-6a44-4c5e-8f0d-2f1f3b7c5a10"])
    default_currency_code: str | None = Field(default=None, description="Default currency.", examples=["INR"])
    tax_identifier: str | None = Field(default=None, description="Tax registration number.", examples=["29ABCDE1234F1Z5"])
    status: str = Field(..., description="ACTIVE or INACTIVE.", examples=["ACTIVE"])


class CreateVendorRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    id: str | None = None
    organization_id: int | None = None
    vendor_code: str | None = None
    vendor_name: str | None = None
    status: str | None = None


class UpdateVendorRequest(BaseModel):
    """Body of PATCH /rest/v1/vendor. The reference lists these fields; other columns of the record are accepted too."""

    model_config = ConfigDict(extra="allow")

    vendor_email: str | None = Field(default=None, description="The vendor's email.", examples=["payables@example.com"])
    status: str | None = Field(default=None, description="ACTIVE or INACTIVE.", examples=["ACTIVE"])


class UpdateVendorRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    id: str | None = None
    vendor_email: str | None = None
    status: str | None = None
