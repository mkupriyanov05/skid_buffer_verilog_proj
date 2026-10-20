module skidbuffer #(
    parameter DATASIZE = 32,
)(
    input wire [DATASIZE-1:0] s_data,
    output reg s_ready,
    input wire s_valid,

    output reg [DATASIZE-1:0] m_data,
    input wire m_ready,
    output reg m_valid,

    input wire clk
);
    
    reg [DATASIZE-1:0] skid_data;
    reg skid_valid;

    always @(posedge clk) begin  
        if (m_ready && m_valid)
            m_data <= s_data;
        if (!m_ready && m_valid) begin
            skid_data <= s_data;
            s_ready <= 0;
        end
        if (!s_ready && m_ready) begin
            m_data <= skid_data;
            s_ready <= 1;
        end
    end


endmodule